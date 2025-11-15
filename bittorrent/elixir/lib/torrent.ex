defmodule Torrent do
  @moduledoc "What we need to know about a single-file torrent, whether it came from a .torrent file or a magnet link."

  defmodule Error do
    @moduledoc "Something went wrong talking to a tracker or a peer, or with what they sent."
    defexception [:message]
  end

  defstruct [:tracker_url, :info_hash, :length, :piece_length, :piece_hashes]

  def from_file(path) do
    metainfo = path |> File.read!() |> Bencode.decode()
    # The info hash is the SHA-1 of the info dictionary exactly as bencoded.
    info = Map.fetch!(metainfo, "info")
    from_info(Map.fetch!(metainfo, "announce"), info, sha1(Bencode.encode(info)))
  end

  @doc "For magnet links, where the info dictionary arrives from a peer instead of a file."
  def from_info(tracker_url, info, info_hash) do
    %Torrent{
      tracker_url: tracker_url,
      info_hash: info_hash,
      length: Map.fetch!(info, "length"),
      piece_length: Map.fetch!(info, "piece length"),
      piece_hashes: for(<<hash::binary-size(20) <- Map.fetch!(info, "pieces")>>, do: hash)
    }
  end

  @doc "Every piece is piece_length long except the last, which gets whatever is left over."
  def size_of_piece(%Torrent{} = torrent, index) do
    min(torrent.piece_length, torrent.length - index * torrent.piece_length)
  end

  def describe(%Torrent{} = torrent) do
    Enum.join(
      [
        "Tracker URL: #{torrent.tracker_url}",
        "Length: #{torrent.length}",
        "Info Hash: #{hex(torrent.info_hash)}",
        "Piece Length: #{torrent.piece_length}",
        "Piece Hashes:" | Enum.map(torrent.piece_hashes, &hex/1)
      ],
      "\n"
    )
  end

  def sha1(data), do: :crypto.hash(:sha, data)

  def hex(bytes), do: Base.encode16(bytes, case: :lower)
end
