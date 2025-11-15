defmodule PeerConnection do
  @moduledoc """
  One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3)
  and the extension protocol (BEP 10).

  The connection is a struct, so every function that reads messages returns
  the updated connection: it tracks choke, unchoke, bitfield and extension
  handshake messages as they go past.
  """

  import Bitwise
  alias Torrent.Error

  @protocol "BitTorrent protocol"
  @block_size 16 * 1024
  @max_pending_requests 5
  @connect_timeout 10_000
  # A peer that goes quiet this long isn't coming back.
  @read_timeout 30_000

  # The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
  @our_metadata_extension_id 16

  @choke 0
  @unchoke 1
  @interested 2
  @bitfield 5
  @request 6
  @piece 7
  @extended 20

  defstruct [
    :socket,
    :remote_peer_id,
    :remote_metadata_extension_id,
    remote_supports_extensions: false,
    saw_bitfield: false,
    choked: true,
    sent_interested: false
  ]

  @doc """
  Our peer ID, picked once per run. Letters and digits only, so it can go into
  the tracker URL as-is.
  """
  def our_peer_id do
    case :persistent_term.get({__MODULE__, :peer_id}, nil) do
      nil ->
        alphabet = ~c"abcdefghijklmnopqrstuvwxyz0123456789"
        # A client tag, as the common peer ID convention suggests.
        id = for _ <- 1..12, into: "-EX0001-", do: <<Enum.random(alphabet)>>
        :persistent_term.put({__MODULE__, :peer_id}, id)
        id

      id ->
        id
    end
  end

  @doc "Connects and does the opening handshake. With extensions on, we also say we speak BEP 10."
  def open({host, port}, info_hash, with_extensions) do
    options = [:binary, active: false, packet: :raw, nodelay: true]

    case :gen_tcp.connect(host, port, options, @connect_timeout) do
      {:ok, socket} ->
        try do
          handshake(%PeerConnection{socket: socket}, info_hash, with_extensions)
        rescue
          e ->
            :gen_tcp.close(socket)
            reraise e, __STACKTRACE__
        end

      {:error, reason} ->
        raise Error, "can't connect: #{:inet.format_error(reason)}"
    end
  end

  def close(%PeerConnection{socket: socket}), do: :gen_tcp.close(socket)

  defp handshake(connection, info_hash, with_extensions) do
    # Bit 20 from the right says "I support the extension protocol".
    reserved = if with_extensions, do: <<0, 0, 0, 0, 0, 0x10, 0, 0>>, else: <<0::64>>

    send!(connection, [byte_size(@protocol), @protocol, reserved, info_hash, our_peer_id()])

    <<protocol_length>> = read!(connection, 1)
    protocol = read!(connection, protocol_length)
    <<_::binary-size(5), their_flags, _::binary-size(2)>> = read!(connection, 8)
    their_info_hash = read!(connection, 20)
    remote_peer_id = read!(connection, 20)

    if protocol != @protocol do
      raise Error, "peer didn't answer with a BitTorrent handshake"
    end

    if their_info_hash != info_hash do
      raise Error, "peer is serving a different torrent"
    end

    %{
      connection
      | remote_peer_id: remote_peer_id,
        remote_supports_extensions: (their_flags &&& 0x10) != 0
    }
  end

  @doc """
  Waits for the peer's bitfield, then trades extension handshakes if the
  peer supports them. Afterwards we know which ID it wants for ut_metadata.
  """
  def exchange_extension_handshakes(connection) do
    connection = wait_until(connection, & &1.saw_bitfield)

    if connection.remote_supports_extensions do
      dictionary = Bencode.encode(%{"m" => %{"ut_metadata" => @our_metadata_extension_id}})
      send_message!(connection, @extended, [0, dictionary])
      wait_until(connection, &(&1.remote_metadata_extension_id != nil))
    else
      connection
    end
  end

  @doc """
  Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks
  it against the info hash. Returns `{connection, info}`.
  """
  def fetch_metadata(%PeerConnection{remote_metadata_extension_id: nil}, _info_hash) do
    raise Error, "peer doesn't support the metadata extension"
  end

  def fetch_metadata(connection, info_hash) do
    request = Bencode.encode(%{"msg_type" => 0, "piece" => 0})
    send_message!(connection, @extended, [<<connection.remote_metadata_extension_id>>, request])
    receive_metadata(connection, info_hash)
  end

  defp receive_metadata(connection, info_hash) do
    case next_message(connection) do
      {connection, {@extended, <<@our_metadata_extension_id, body::binary>>}} ->
        # The payload is a bencoded header, and the metadata itself follows straight after it.
        {header, metadata} = Bencode.decode_prefix(body)

        if not is_map(header) or header["msg_type"] != 1 do
          raise Error, "peer rejected our metadata request"
        end

        if Torrent.sha1(metadata) != info_hash do
          raise Error, "metadata from peer doesn't match the info hash"
        end

        {connection, Bencode.decode(metadata)}

      {connection, _other} ->
        receive_metadata(connection, info_hash)
    end
  end

  @doc """
  Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and
  checks its hash. Returns `{connection, piece}`.
  """
  def download_piece(connection, index, size, expected_hash) do
    connection =
      if connection.sent_interested do
        connection
      else
        send_message!(connection, @interested, <<>>)
        %{connection | sent_interested: true}
      end

    connection = wait_until(connection, &(not &1.choked))

    block_count = div(size + @block_size - 1, @block_size)
    {connection, blocks} = fetch_blocks(connection, {index, size, block_count}, 0, %{})

    # Blocks are keyed by their offset, so sorting puts them back in order.
    piece = blocks |> Enum.sort() |> Enum.map(fn {_begin, data} -> data end) |> IO.iodata_to_binary()

    if Torrent.sha1(piece) != expected_hash do
      raise Error, "piece #{index} failed its hash check"
    end

    {connection, piece}
  end

  defp fetch_blocks(connection, {index, _size, block_count} = piece, requested, blocks) do
    received = map_size(blocks)

    if received >= block_count do
      {connection, blocks}
    else
      # Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
      requested = request_blocks(connection, piece, requested, received)

      case next_message(connection) do
        {_connection, {@choke, _payload}} ->
          raise Error, "peer choked us mid-piece"

        {connection, {@piece, <<piece_index::32, begin::32, data::binary>>}} when piece_index == index ->
          fetch_blocks(connection, piece, requested, Map.put(blocks, begin, data))

        {connection, _other} ->
          fetch_blocks(connection, piece, requested, blocks)
      end
    end
  end

  defp request_blocks(connection, {index, size, block_count} = piece, requested, received) do
    if requested < block_count and requested - received < @max_pending_requests do
      begin = requested * @block_size
      length = min(@block_size, size - begin)
      send_message!(connection, @request, <<index::32, begin::32, length::32>>)
      request_blocks(connection, piece, requested + 1, received)
    else
      requested
    end
  end

  defp wait_until(connection, done?) do
    if done?.(connection) do
      connection
    else
      {connection, _message} = next_message(connection)
      wait_until(connection, done?)
    end
  end

  # Skips keep-alives, and updates the connection for choke, unchoke, bitfield
  # and extension handshake messages as they go past.
  defp next_message(connection) do
    case read!(connection, 4) do
      <<0::32>> ->
        next_message(connection)

      <<length::32>> ->
        # :gen_tcp.recv waits until it has all `length` bytes, however TCP splits them up.
        <<id, payload::binary>> = read!(connection, length)
        {track(connection, id, payload), {id, payload}}
    end
  end

  defp track(connection, @choke, _payload), do: %{connection | choked: true}
  defp track(connection, @unchoke, _payload), do: %{connection | choked: false}
  defp track(connection, @bitfield, _payload), do: %{connection | saw_bitfield: true}

  defp track(connection, @extended, <<0, dictionary::binary>>) do
    case Bencode.decode(dictionary) do
      %{"m" => %{"ut_metadata" => id}} when is_integer(id) ->
        %{connection | remote_metadata_extension_id: id}

      _ ->
        connection
    end
  end

  defp track(connection, _id, _payload), do: connection

  defp send_message!(connection, id, payload) do
    send!(connection, [<<(IO.iodata_length(payload) + 1)::32, id>>, payload])
  end

  defp send!(%PeerConnection{socket: socket}, data) do
    case :gen_tcp.send(socket, data) do
      :ok -> :ok
      {:error, reason} -> raise Error, describe_error(reason)
    end
  end

  # :gen_tcp.recv with a length of 0 means "whatever is there", so an empty read is special.
  defp read!(_connection, 0), do: <<>>

  defp read!(%PeerConnection{socket: socket}, length) do
    case :gen_tcp.recv(socket, length, @read_timeout) do
      {:ok, data} -> data
      {:error, reason} -> raise Error, describe_error(reason)
    end
  end

  defp describe_error(:closed), do: "peer closed the connection"
  defp describe_error(:timeout), do: "peer went quiet"
  defp describe_error(reason), do: "#{:inet.format_error(reason)}"
end
