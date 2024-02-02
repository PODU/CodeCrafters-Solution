# frozen_string_literal: true

require "json"
require_relative "bencode"
require_relative "downloader"
require_relative "magnet"
require_relative "peer_connection"
require_relative "torrent"
require_relative "tracker"

# Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
UNKNOWN_LENGTH = 999

def downloader_for(torrent, with_extensions)
  peers = Tracker.peers(torrent.tracker_url, torrent.info_hash, torrent.length)
  Downloader.new(torrent, peers, with_extensions)
end

def magnet_handshake(magnet)
  Tracker.peers(magnet.tracker_url, magnet.info_hash, UNKNOWN_LENGTH).each do |peer|
    PeerConnection.open(peer, magnet.info_hash, true) do |connection|
      connection.exchange_extension_handshakes
      puts "Peer ID: #{Torrent.hex(connection.remote_peer_id)}"
      extension_id = connection.remote_metadata_extension_id
      puts "Peer Metadata Extension ID: #{extension_id}" unless extension_id.nil?
    end
    return
  rescue StandardError => e
    warn "Skipping peer #{peer}: #{e.message}"
  end
  raise IOError, "couldn't complete a handshake with any peer"
end

# Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time.
def magnet_torrent(magnet)
  Tracker.peers(magnet.tracker_url, magnet.info_hash, UNKNOWN_LENGTH).each do |peer|
    torrent = PeerConnection.open(peer, magnet.info_hash, true) do |connection|
      connection.exchange_extension_handshakes
      Torrent.from_info(magnet.tracker_url, connection.fetch_metadata(magnet.info_hash), magnet.info_hash)
    end
    return torrent
  rescue StandardError => e
    warn "Skipping peer #{peer}: #{e.message}"
  end
  raise IOError, "no peer would give us the torrent's metadata"
end

def parse_peer(text)
  host, _, port = text.rpartition(":")
  Peer.new(host: host, port: Integer(port, 10))
end

# Swaps bencode's raw types for ones JSON prints nicely: byte strings become text.
def to_json_value(value)
  case value
  when String then value.dup.force_encoding(Encoding::UTF_8).scrub
  when Array then value.map { |item| to_json_value(item) }
  when Hash then value.to_h { |key, item| [to_json_value(key), to_json_value(item)] }
  else value
  end
end

if ARGV.length < 2
  warn "Usage: ./your_program.sh <command> [args...]"
  exit 1
end

# Lines end in "\n" even on Windows, and binary-ish text goes out byte for byte.
$stdout.binmode

begin
  case ARGV[0]
  when "decode"
    puts JSON.generate(to_json_value(Bencode.decode(ARGV[1])))
  when "info"
    puts Torrent.from_file(ARGV[1]).describe
  when "peers"
    torrent = Torrent.from_file(ARGV[1])
    Tracker.peers(torrent.tracker_url, torrent.info_hash, torrent.length).each { |peer| puts peer }
  when "handshake"
    torrent = Torrent.from_file(ARGV[1])
    PeerConnection.open(parse_peer(ARGV[2]), torrent.info_hash, false) do |connection|
      puts "Peer ID: #{Torrent.hex(connection.remote_peer_id)}"
    end
  when "download_piece"
    torrent = Torrent.from_file(ARGV[3])
    downloader_for(torrent, false).download_piece(Integer(ARGV[4], 10), ARGV[2])
  when "download"
    torrent = Torrent.from_file(ARGV[3])
    downloader_for(torrent, false).download_all(ARGV[2])
  when "magnet_parse"
    magnet = Magnet.parse(ARGV[1])
    puts "Tracker URL: #{magnet.tracker_url}"
    puts "Info Hash: #{Torrent.hex(magnet.info_hash)}"
  when "magnet_handshake"
    magnet_handshake(Magnet.parse(ARGV[1]))
  when "magnet_info"
    puts magnet_torrent(Magnet.parse(ARGV[1])).describe
  when "magnet_download_piece"
    torrent = magnet_torrent(Magnet.parse(ARGV[3]))
    downloader_for(torrent, true).download_piece(Integer(ARGV[4], 10), ARGV[2])
  when "magnet_download"
    torrent = magnet_torrent(Magnet.parse(ARGV[3]))
    downloader_for(torrent, true).download_all(ARGV[2])
  else
    warn "Unknown command: #{ARGV[0]}"
    exit 1
  end
rescue StandardError => e
  warn "Error: #{e.message}"
  exit 1
end
