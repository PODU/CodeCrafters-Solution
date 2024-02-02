# frozen_string_literal: true

require "digest"
require_relative "bencode"

# What we need to know about a single-file torrent, whether it came from a
# .torrent file or a magnet link. The info hash and piece hashes are raw 20-byte
# binary strings.
class Torrent < Data.define(:tracker_url, :info_hash, :length, :piece_length, :piece_hashes)
  def self.from_file(path)
    metainfo = Bencode.decode(File.binread(path))
    announce = metainfo.fetch("announce").dup.force_encoding(Encoding::UTF_8)
    info = metainfo.fetch("info")
    # The info hash is the SHA-1 of the info dictionary exactly as bencoded.
    from_info(announce, info, Torrent.sha1(Bencode.encode(info)))
  end

  # For magnet links, where the info dictionary arrives from a peer instead of a file.
  def self.from_info(tracker_url, info, info_hash)
    pieces = info.fetch("pieces")
    hashes = (0...pieces.bytesize).step(20).map { |start| pieces.byteslice(start, 20) }
    new(tracker_url: tracker_url, info_hash: info_hash, length: info.fetch("length"),
        piece_length: info.fetch("piece length"), piece_hashes: hashes)
  end

  def self.sha1(data)
    Digest::SHA1.digest(data)
  end

  def self.hex(bytes)
    bytes.unpack1("H*")
  end

  # Every piece is piece_length long except the last, which gets whatever is left over.
  def size_of_piece(index)
    [piece_length, length - (index * piece_length)].min
  end

  def describe
    lines = [
      "Tracker URL: #{tracker_url}",
      "Length: #{length}",
      "Info Hash: #{Torrent.hex(info_hash)}",
      "Piece Length: #{piece_length}",
      "Piece Hashes:"
    ]
    lines.concat(piece_hashes.map { |hash| Torrent.hex(hash) })
    lines.join("\n")
  end
end
