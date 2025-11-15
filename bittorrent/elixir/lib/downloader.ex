defmodule Downloader do
  @moduledoc """
  Downloads pieces from several peers at once. Pieces sit in a shared queue (an
  Agent) and each peer gets its own Task that takes the next one. If a peer
  fails, its piece goes back in the queue for another peer, and that peer is
  dropped.
  """

  alias Torrent.Error

  @max_peers 5

  defstruct [:torrent, :peers, :with_extensions]

  def new(torrent, peers, with_extensions) do
    %Downloader{torrent: torrent, peers: peers, with_extensions: with_extensions}
  end

  def download_piece(downloader, index, output), do: download(downloader, [index], output, 0)

  def download_all(downloader, output) do
    count = length(downloader.torrent.piece_hashes)
    download(downloader, Enum.to_list(0..(count - 1)//1), output, nil)
  end

  # Writes each piece to the file as soon as it arrives. An offset of 0 puts
  # everything at the start, for single-piece downloads. nil puts each piece at
  # its real place in the file.
  defp download(%Downloader{peers: []}, _pieces, _output, _offset) do
    raise Error, "the tracker didn't give us any peers"
  end

  defp download(downloader, pieces, output, offset) do
    {:ok, queue} = Agent.start_link(fn -> {:queue.from_list(pieces), length(pieces)} end)

    # Not :raw, so the file is an I/O server every worker can write to.
    # Positional writes from several processes are safe.
    file = File.open!(output, [:write, :binary])

    try do
      downloader.peers
      |> Enum.take(@max_peers)
      |> Enum.map(fn peer -> Task.async(fn -> work(downloader, peer, queue, file, offset) end) end)
      |> Task.await_many(:infinity)
    after
      File.close(file)
    end

    remaining = Agent.get(queue, fn {_pieces, remaining} -> remaining end)
    Agent.stop(queue)

    if remaining > 0 do
      raise Error, "every peer failed with #{remaining} piece(s) still missing"
    end

    :ok
  end

  defp work(downloader, peer, queue, file, offset) do
    torrent = downloader.torrent
    connection = PeerConnection.open(peer, torrent.info_hash, downloader.with_extensions)

    try do
      work_loop(connection, torrent, List.to_tuple(torrent.piece_hashes), queue, file, offset)
    after
      PeerConnection.close(connection)
    end
  rescue
    e -> IO.puts(:stderr, "Giving up on peer #{Tracker.describe(peer)}: #{Exception.message(e)}")
  end

  defp work_loop(connection, torrent, hashes, queue, file, offset) do
    case take(queue) do
      :done ->
        :ok

      # Nothing to take, but other workers still have pieces in hand that may come back.
      :wait ->
        Process.sleep(200)
        work_loop(connection, torrent, hashes, queue, file, offset)

      {:ok, index} ->
        connection =
          try do
            {connection, piece} =
              PeerConnection.download_piece(
                connection,
                index,
                Torrent.size_of_piece(torrent, index),
                elem(hashes, index)
              )

            :ok = :file.pwrite(file, offset || index * torrent.piece_length, piece)
            Agent.update(queue, fn {pieces, remaining} -> {pieces, remaining - 1} end)
            connection
          rescue
            e ->
              # Someone else can have a go.
              Agent.update(queue, fn {pieces, remaining} -> {:queue.in_r(index, pieces), remaining} end)
              reraise e, __STACKTRACE__
          end

        work_loop(connection, torrent, hashes, queue, file, offset)
    end
  end

  defp take(queue) do
    Agent.get_and_update(queue, fn
      {_pieces, 0} = state ->
        {:done, state}

      {pieces, remaining} = state ->
        case :queue.out(pieces) do
          {{:value, index}, rest} -> {{:ok, index}, {rest, remaining}}
          {:empty, _} -> {:wait, state}
        end
    end)
  end
end
