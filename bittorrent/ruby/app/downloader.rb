# frozen_string_literal: true

require_relative "peer_connection"

# Downloads pieces from several peers at once. Pieces sit in a shared queue and
# each peer gets its own thread that takes the next one. If a peer fails, its
# piece goes back in the queue for another peer, and that peer is dropped.
class Downloader
  MAX_PEERS = 5

  def initialize(torrent, peers, with_extensions)
    @torrent = torrent
    @peers = peers
    @with_extensions = with_extensions
    @lock = Mutex.new
    @remaining = 0
  end

  def download_piece(index, output)
    download([index], output, 0)
  end

  def download_all(output)
    download((0...@torrent.piece_hashes.size).to_a, output, nil)
  end

  private

  # Writes each piece to the file as soon as it arrives. An offset_override of 0
  # puts everything at the start, for single-piece downloads. nil puts each piece
  # at its real place in the file.
  def download(pieces, output, offset_override)
    raise IOError, "the tracker didn't give us any peers" if @peers.empty?

    queue = Thread::Queue.new(pieces)
    @remaining = pieces.size
    File.open(output, "wb") do |file|
      workers = @peers.first(MAX_PEERS).map do |peer|
        Thread.new { work(peer, queue, file, offset_override) }
      end
      workers.each(&:join)
    end

    left = remaining
    raise IOError, "every peer failed with #{left} piece(s) still missing" if left.positive?
  end

  def work(peer, queue, file, offset_override)
    PeerConnection.open(peer, @torrent.info_hash, @with_extensions) do |connection|
      while remaining.positive?
        # Wait with a timeout rather than forever, so we notice when other workers have finished everything.
        index = queue.pop(timeout: 0.2)
        next if index.nil?

        begin
          piece = connection.download_piece(index, @torrent.size_of_piece(index), @torrent.piece_hashes[index])
          file.pwrite(piece, offset_override || (index * @torrent.piece_length)) # positional, so safe from several threads
          @lock.synchronize { @remaining -= 1 }
        rescue StandardError
          queue.push(index) # someone else can have a go
          raise
        end
      end
    end
  rescue StandardError => e
    warn "Giving up on peer #{peer}: #{e.message}"
  end

  def remaining
    @lock.synchronize { @remaining }
  end
end
