# frozen_string_literal: true

require "net/http"
require "uri"
require_relative "bencode"
require_relative "peer_connection"

# A peer's address, printed as ip:port.
Peer = Data.define(:host, :port) do
  def to_s
    "#{host}:#{port}"
  end
end

# Asks an HTTP tracker which peers have the torrent.
module Tracker
  MAX_REDIRECTS = 5

  module_function

  def peers(tracker_url, info_hash, bytes_left)
    query = "info_hash=#{percent_encode(info_hash)}" \
            "&peer_id=#{PeerConnection::PEER_ID}" \
            "&port=6881&uploaded=0&downloaded=0" \
            "&left=#{bytes_left}" \
            "&compact=1"
    uri = URI("#{tracker_url}#{tracker_url.include?('?') ? '&' : '?'}#{query}")

    answer = Bencode.decode(get(uri))
    reason = answer["failure reason"]
    raise IOError, "tracker refused: #{reason.dup.force_encoding(Encoding::UTF_8)}" if reason.is_a?(String)

    compact = answer["peers"]
    raise IOError, "tracker didn't send a compact peer list" unless compact.is_a?(String)

    decode_compact_peers(compact)
  end

  # Net::HTTP doesn't follow redirects by itself, so we do, a few times.
  def get(uri)
    MAX_REDIRECTS.times do
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                                     open_timeout: 10, read_timeout: 20) do |http|
        http.request_get(uri.request_uri)
      end
      case response
      when Net::HTTPRedirection
        uri = URI.join(uri.to_s, response["location"])
      when Net::HTTPOK
        return response.body.to_s.b
      else
        raise IOError, "tracker answered with HTTP #{response.code}"
      end
    end
    raise IOError, "tracker redirected too many times"
  end

  # Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port.
  def decode_compact_peers(compact)
    (0..(compact.bytesize - 6)).step(6).map do |start|
      *address, port = compact.byteslice(start, 6).unpack("C4n")
      Peer.new(host: address.join("."), port: port)
    end
  end

  # URL-encodes raw bytes. The info hash is binary, so it can't go through a text encoder.
  def percent_encode(bytes)
    bytes.each_byte.map do |byte|
      char = byte.chr
      char.match?(/[A-Za-z0-9\-_.~]/) ? char : format("%%%02X", byte)
    end.join
  end
end
