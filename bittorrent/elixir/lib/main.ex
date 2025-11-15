defmodule Main do
  @moduledoc "The escript entry point: `./your_program.sh <command> [args...]`."

  # Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
  @unknown_length 999

  def main([command, _ | _] = args) do
    run(command, tl(args))
  rescue
    e ->
      IO.puts(:stderr, "Error: #{Exception.message(e)}")
      System.halt(1)
  end

  def main(_) do
    IO.puts(:stderr, "Usage: ./your_program.sh <command> [args...]")
    System.halt(1)
  end

  defp run("decode", [text | _]) do
    text |> Bencode.decode() |> to_json() |> Json.encode() |> IO.puts()
  end

  defp run("info", [path | _]) do
    path |> Torrent.from_file() |> Torrent.describe() |> IO.puts()
  end

  defp run("peers", [path | _]) do
    torrent = Torrent.from_file(path)

    for peer <- Tracker.peers(torrent.tracker_url, torrent.info_hash, torrent.length) do
      IO.puts(Tracker.describe(peer))
    end
  end

  defp run("handshake", [path, peer | _]) do
    torrent = Torrent.from_file(path)
    connection = PeerConnection.open(parse_peer(peer), torrent.info_hash, false)
    IO.puts("Peer ID: #{Torrent.hex(connection.remote_peer_id)}")
    PeerConnection.close(connection)
  end

  defp run("download_piece", [_dash_o, output, path, index | _]) do
    path
    |> Torrent.from_file()
    |> downloader_for(false)
    |> Downloader.download_piece(String.to_integer(index), output)
  end

  defp run("download", [_dash_o, output, path | _]) do
    path |> Torrent.from_file() |> downloader_for(false) |> Downloader.download_all(output)
  end

  defp run("magnet_parse", [link | _]) do
    magnet = Magnet.parse(link)
    IO.puts("Tracker URL: #{magnet.tracker_url || "null"}")
    IO.puts("Info Hash: #{Torrent.hex(magnet.info_hash)}")
  end

  defp run("magnet_handshake", [link | _]), do: magnet_handshake(Magnet.parse(link))

  defp run("magnet_info", [link | _]) do
    link |> Magnet.parse() |> magnet_torrent() |> Torrent.describe() |> IO.puts()
  end

  defp run("magnet_download_piece", [_dash_o, output, link, index | _]) do
    link
    |> Magnet.parse()
    |> magnet_torrent()
    |> downloader_for(true)
    |> Downloader.download_piece(String.to_integer(index), output)
  end

  defp run("magnet_download", [_dash_o, output, link | _]) do
    link |> Magnet.parse() |> magnet_torrent() |> downloader_for(true) |> Downloader.download_all(output)
  end

  defp run(command, _args)
       when command in ~w(decode info peers handshake download_piece download magnet_parse
                          magnet_handshake magnet_info magnet_download_piece magnet_download) do
    raise ArgumentError, "not enough arguments for #{command}"
  end

  defp run(command, _args) do
    IO.puts(:stderr, "Unknown command: #{command}")
    System.halt(1)
  end

  defp downloader_for(torrent, with_extensions) do
    peers = Tracker.peers(torrent.tracker_url, torrent.info_hash, torrent.length)
    Downloader.new(torrent, peers, with_extensions)
  end

  defp magnet_handshake(magnet) do
    peers = Tracker.peers(magnet.tracker_url, magnet.info_hash, @unknown_length)

    found =
      Enum.find_value(peers, fn peer ->
        with_peer(peer, magnet.info_hash, fn connection ->
          IO.puts("Peer ID: #{Torrent.hex(connection.remote_peer_id)}")

          if connection.remote_metadata_extension_id != nil do
            IO.puts("Peer Metadata Extension ID: #{connection.remote_metadata_extension_id}")
          end

          :ok
        end)
      end)

    found || raise(Torrent.Error, "couldn't complete a handshake with any peer")
  end

  # Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time.
  defp magnet_torrent(magnet) do
    peers = Tracker.peers(magnet.tracker_url, magnet.info_hash, @unknown_length)

    torrent =
      Enum.find_value(peers, fn peer ->
        with_peer(peer, magnet.info_hash, fn connection ->
          {_connection, info} = PeerConnection.fetch_metadata(connection, magnet.info_hash)
          Torrent.from_info(magnet.tracker_url, info, magnet.info_hash)
        end)
      end)

    torrent || raise(Torrent.Error, "no peer would give us the torrent's metadata")
  end

  # Connects with extensions on, trades extension handshakes, and calls `fun`.
  # Returns nil (and says so) if anything goes wrong, so the caller can try the next peer.
  defp with_peer(peer, info_hash, fun) do
    connection = PeerConnection.open(peer, info_hash, true)

    try do
      connection |> PeerConnection.exchange_extension_handshakes() |> fun.()
    after
      PeerConnection.close(connection)
    end
  rescue
    e ->
      IO.puts(:stderr, "Skipping peer #{Tracker.describe(peer)}: #{Exception.message(e)}")
      nil
  end

  # "1.2.3.4:6881". The port is split off at the last colon. The host is kept as
  # a charlist, which :gen_tcp takes as either an IP address or a host name.
  defp parse_peer(text) do
    {host_parts, [port]} = text |> String.split(":") |> Enum.split(-1)
    {host_parts |> Enum.join(":") |> String.to_charlist(), String.to_integer(port)}
  end

  # Swaps bencode's raw types for ones Json prints: byte strings become text,
  # and dictionaries become objects with their keys in byte order.
  defp to_json(bytes) when is_binary(bytes), do: String.replace_invalid(bytes)
  defp to_json(list) when is_list(list), do: Enum.map(list, &to_json/1)

  defp to_json(map) when is_map(map) do
    {:object, map |> Enum.sort() |> Enum.map(fn {key, value} -> {to_json(key), to_json(value)} end)}
  end

  defp to_json(number), do: number
end
