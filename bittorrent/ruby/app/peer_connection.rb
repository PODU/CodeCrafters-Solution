# frozen_string_literal: true

require "securerandom"
require "socket"
require_relative "bencode"
require_relative "torrent"

# One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3)
# and the extension protocol (BEP 10). Everything on the wire is a binary string.
class PeerConnection
  # Picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
  # "-RB0001-" is a client tag, as the common peer ID convention suggests.
  PEER_ID = ("-RB0001-" + Array.new(12) { SecureRandom.alphanumeric(1).downcase }.join).b.freeze

  PROTOCOL = "BitTorrent protocol".b.freeze
  BLOCK_SIZE = 16 * 1024
  MAX_PENDING_REQUESTS = 5

  # The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
  OUR_METADATA_EXTENSION_ID = 16

  CHOKE = 0
  UNCHOKE = 1
  INTERESTED = 2
  BITFIELD = 5
  REQUEST = 6
  PIECE = 7
  EXTENDED = 20

  Message = Data.define(:id, :payload)

  # remote_metadata_extension_id is the peer's ID for ut_metadata, or nil if it doesn't support it.
  attr_reader :remote_peer_id, :remote_metadata_extension_id

  # Connects and does the opening handshake. With extensions on, we also say we
  # speak BEP 10. With a block, yields the connection and closes it afterwards.
  def self.open(peer, info_hash, with_extensions)
    socket = Socket.tcp(peer.host, peer.port, connect_timeout: 10)
    begin
      socket.timeout = 30 # a peer that goes quiet this long isn't coming back
      connection = new(socket, info_hash, with_extensions)
    rescue StandardError
      socket.close
      raise
    end
    return connection unless block_given?

    begin
      yield connection
    ensure
      connection.close
    end
  end

  def initialize(socket, info_hash, with_extensions)
    @socket = socket
    @remote_metadata_extension_id = nil
    @saw_bitfield = false
    @choked = true
    @sent_interested = false
    handshake(info_hash.b, with_extensions)
  end

  # Waits for the peer's bitfield, then trades extension handshakes if the peer
  # supports them. Afterwards we know which ID it wants for ut_metadata.
  def exchange_extension_handshakes
    next_message until @saw_bitfield
    return unless @remote_supports_extensions

    dictionary = Bencode.encode({ "m" => { "ut_metadata" => OUR_METADATA_EXTENSION_ID } })
    send_message(EXTENDED, "\x00".b + dictionary)
    next_message while @remote_metadata_extension_id.nil?
  end

  # Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash.
  def fetch_metadata(info_hash)
    raise IOError, "peer doesn't support the metadata extension" if @remote_metadata_extension_id.nil?

    request = Bencode.encode({ "msg_type" => 0, "piece" => 0 })
    send_message(EXTENDED, [@remote_metadata_extension_id].pack("C") + request)

    loop do
      message = next_message
      next unless message.id == EXTENDED && message.payload.getbyte(0) == OUR_METADATA_EXTENSION_ID

      # The payload is a bencoded header, and the metadata itself follows straight after it.
      body = message.payload.byteslice(1..)
      header, header_end = Bencode.decode_prefix(body)
      raise IOError, "peer rejected our metadata request" unless header.is_a?(Hash) && header["msg_type"] == 1

      metadata = body.byteslice(header_end..)
      raise IOError, "metadata from peer doesn't match the info hash" if Torrent.sha1(metadata) != info_hash.b

      return Bencode.decode(metadata)
    end
  end

  # Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash.
  def download_piece(index, size, expected_hash)
    unless @sent_interested
      send_message(INTERESTED, "".b)
      @sent_interested = true
    end
    next_message while @choked

    piece = "\x00".b * size
    block_count = (size + BLOCK_SIZE - 1) / BLOCK_SIZE
    requested = 0
    received = 0
    while received < block_count
      # Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
      while requested < block_count && requested - received < MAX_PENDING_REQUESTS
        start = requested * BLOCK_SIZE
        send_message(REQUEST, [index, start, [BLOCK_SIZE, size - start].min].pack("N3"))
        requested += 1
      end

      message = next_message
      raise IOError, "peer choked us mid-piece" if message.id == CHOKE
      next unless message.id == PIECE

      piece_index, start = message.payload.unpack("N2")
      next unless piece_index == index

      block = message.payload.byteslice(8..)
      raise IOError, "peer sent a block outside piece #{index}" if start + block.bytesize > size

      piece.bytesplice(start, block.bytesize, block)
      received += 1
    end

    raise IOError, "piece #{index} failed its hash check" if Torrent.sha1(piece) != expected_hash.b

    piece
  end

  def close
    @socket.close
  end

  private

  def handshake(info_hash, with_extensions)
    reserved = "\x00".b * 8
    reserved.setbyte(5, 0x10) if with_extensions # bit 20 from the right says "I support the extension protocol"
    @socket.write([PROTOCOL.bytesize].pack("C") + PROTOCOL + reserved + info_hash + PEER_ID)

    protocol = read_exactly(read_exactly(1).getbyte(0))
    their_reserved = read_exactly(8)
    their_info_hash = read_exactly(20)
    @remote_peer_id = read_exactly(20)
    raise IOError, "peer didn't answer with a BitTorrent handshake" if protocol != PROTOCOL
    raise IOError, "peer is serving a different torrent" if their_info_hash != info_hash

    @remote_supports_extensions = their_reserved.getbyte(5).anybits?(0x10)
  end

  # Reads the next message, skipping keep-alives, and keeps track of the state
  # messages (choke, unchoke, bitfield, extension handshake) along the way.
  def next_message
    loop do
      length = read_exactly(4).unpack1("N")
      next if length.zero? # keep-alive

      id = read_exactly(1).getbyte(0)
      payload = read_exactly(length - 1) # TCP may hand over a block in pieces, so read until we have it all

      case id
      when CHOKE then @choked = true
      when UNCHOKE then @choked = false
      when BITFIELD then @saw_bitfield = true
      when EXTENDED
        remember_extension_ids(payload) if payload.getbyte(0) == 0
      end
      return Message.new(id: id, payload: payload)
    end
  end

  def remember_extension_ids(payload)
    handshake = Bencode.decode(payload.byteslice(1..))
    extensions = handshake.is_a?(Hash) ? handshake["m"] : nil
    id = extensions.is_a?(Hash) ? extensions["ut_metadata"] : nil
    @remote_metadata_extension_id = id if id.is_a?(Integer)
  end

  def send_message(id, payload)
    @socket.write([payload.bytesize + 1, id].pack("NC") + payload)
  end

  # IO#read keeps reading until it has them all, and comes back short only at end of stream.
  def read_exactly(count)
    data = @socket.read(count)
    raise EOFError, "peer closed the connection" if data.nil? || data.bytesize < count

    data.b
  end
end
