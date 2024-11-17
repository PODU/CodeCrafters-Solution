package codecrafters_bittorrent

import java.io.{BufferedInputStream, BufferedOutputStream, Closeable, DataInputStream, DataOutputStream, IOException}
import java.net.{InetSocketAddress, Socket}
import java.nio.ByteBuffer
import java.nio.charset.StandardCharsets.US_ASCII
import java.security.SecureRandom
import java.util.Arrays
import scala.collection.immutable.SortedMap

/** One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3) and the extension protocol (BEP 10). */
final class PeerConnection private (socket: Socket) extends Closeable:
  import PeerConnection.*

  private val in = new DataInputStream(new BufferedInputStream(socket.getInputStream))
  private val out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream))

  private var peerId: Array[Byte] = Array.emptyByteArray
  private var remoteSupportsExtensions = false
  private var metadataExtensionId: Option[Int] = None
  private var sawBitfield = false
  private var choked = true
  private var sentInterested = false

  def remotePeerId: Array[Byte] = peerId

  def remoteMetadataExtensionId: Option[Int] = metadataExtensionId

  private def handshake(infoHash: Array[Byte], withExtensions: Boolean): Unit =
    val reserved = new Array[Byte](8)
    if withExtensions then reserved(5) = 0x10 // bit 20 from the right says "I support the extension protocol"
    out.writeByte(Protocol.length)
    out.write(Protocol)
    out.write(reserved)
    out.write(infoHash)
    out.write(OurPeerId)
    out.flush()

    val protocolLength = in.readUnsignedByte()
    val protocol = in.readNBytes(protocolLength)
    val theirReserved = in.readNBytes(8)
    val theirInfoHash = in.readNBytes(20)
    peerId = in.readNBytes(20)
    if !Arrays.equals(protocol, Protocol) || peerId.length != 20 then
      throw new IOException("peer didn't answer with a BitTorrent handshake")
    if !Arrays.equals(theirInfoHash, infoHash) then
      throw new IOException("peer is serving a different torrent")
    remoteSupportsExtensions = (theirReserved(5) & 0x10) != 0

  /**
   * Waits for the peer's bitfield, then trades extension handshakes if the
   * peer supports them. Afterwards we know which ID it wants for ut_metadata.
   */
  def exchangeExtensionHandshakes(): Unit =
    while !sawBitfield do nextMessage()
    if remoteSupportsExtensions then
      val dictionary = Bencode.encode(
        Bencode.dict("m" -> Bencode.dict("ut_metadata" -> BValue.BInt(OurMetadataExtensionId.toLong))))
      send(Extended, Array[Byte](0) ++ dictionary)
      while metadataExtensionId.isEmpty do nextMessage()

  /** Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash. */
  def fetchMetadata(infoHash: Array[Byte]): BValue =
    val theirId = metadataExtensionId.getOrElse(throw new IOException("peer doesn't support the metadata extension"))
    val request = Bencode.encode(Bencode.dict("msg_type" -> BValue.BInt(0), "piece" -> BValue.BInt(0)))
    send(Extended, Array[Byte](theirId.toByte) ++ request)

    var metadata: Option[Array[Byte]] = None
    while metadata.isEmpty do
      val message = nextMessage()
      if message.id == Extended && message.payload.nonEmpty && (message.payload(0) & 0xff) == OurMetadataExtensionId then
        // The payload is a bencoded header, and the metadata itself follows straight after it.
        val body = message.payload.drop(1)
        val (header, headerEnd) = Bencode.decodePrefix(body)
        if header.field("msg_type").asLong != 1 then throw new IOException("peer rejected our metadata request")
        metadata = Some(body.drop(headerEnd))

    if !Arrays.equals(Torrent.sha1(metadata.get), infoHash) then
      throw new IOException("metadata from peer doesn't match the info hash")
    Bencode.decode(metadata.get)

  /** Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash. */
  def downloadPiece(index: Int, size: Int, expectedHash: Array[Byte]): Array[Byte] =
    if !sentInterested then
      send(Interested, Array.emptyByteArray)
      sentInterested = true
    while choked do nextMessage()

    val piece = new Array[Byte](size)
    val blockCount = (size + BlockSize - 1) / BlockSize
    var requested = 0
    var received = 0
    while received < blockCount do
      // Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
      while requested < blockCount && requested - received < MaxPendingRequests do
        val begin = requested * BlockSize
        val length = math.min(BlockSize, size - begin)
        send(Request, ByteBuffer.allocate(12).putInt(index).putInt(begin).putInt(length).array())
        requested += 1

      val message = nextMessage()
      if message.id == Choke then throw new IOException("peer choked us mid-piece")
      if message.id == Piece then
        val payload = ByteBuffer.wrap(message.payload)
        val pieceIndex = payload.getInt()
        val begin = payload.getInt()
        if pieceIndex == index then
          payload.get(piece, begin, payload.remaining())
          received += 1

    if !Arrays.equals(Torrent.sha1(piece), expectedHash) then
      throw new IOException(s"piece $index failed its hash check")
    piece

  /**
   * Reads the next message, skipping keep-alives, and keeps track of the
   * state messages (choke, unchoke, bitfield, extension handshake) along the way.
   */
  private def nextMessage(): Message =
    var length = in.readInt()
    while length == 0 do length = in.readInt() // keep-alive
    val id = in.readUnsignedByte()
    val payload = new Array[Byte](length - 1)
    in.readFully(payload) // TCP may hand over a block in pieces, so read until we have it all

    id match
      case Choke    => choked = true
      case Unchoke  => choked = false
      case Bitfield => sawBitfield = true
      case Extended if payload.nonEmpty && payload(0) == 0 => rememberExtensionIds(payload)
      case _        => ()
    Message(id, payload)

  private def rememberExtensionIds(payload: Array[Byte]): Unit =
    val handshake = Bencode.decode(payload.drop(1)).asDict
    val extensions = handshake.get("m") match
      case Some(BValue.BDict(entries)) => entries
      case _                           => SortedMap.empty[String, BValue]
    extensions.get("ut_metadata") match
      case Some(BValue.BInt(id)) => metadataExtensionId = Some(id.toInt)
      case _                     => ()

  private def send(id: Int, payload: Array[Byte]): Unit =
    out.writeInt(payload.length + 1)
    out.writeByte(id)
    out.write(payload)
    out.flush()

  override def close(): Unit = socket.close()

object PeerConnection:
  // Picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
  val OurPeerIdText: String = randomPeerId()
  private val OurPeerId = OurPeerIdText.getBytes(US_ASCII)

  private val Protocol = "BitTorrent protocol".getBytes(US_ASCII)
  private val BlockSize = 16 * 1024
  private val MaxPendingRequests = 5

  // The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
  private val OurMetadataExtensionId = 16

  // BEP 3 message IDs, plus 20 for BEP 10.
  private final val Choke = 0
  private final val Unchoke = 1
  private final val Interested = 2
  private final val Bitfield = 5
  private final val Request = 6
  private final val Piece = 7
  private final val Extended = 20

  final case class Message(id: Int, payload: Array[Byte])

  def open(peer: InetSocketAddress, infoHash: Array[Byte], withExtensions: Boolean): PeerConnection =
    val socket = new Socket()
    try
      socket.connect(peer, 10_000)
      socket.setSoTimeout(30_000) // a peer that goes quiet this long isn't coming back
      val connection = new PeerConnection(socket)
      connection.handshake(infoHash, withExtensions)
      connection
    catch
      case e: IOException =>
        socket.close()
        throw e

  private def randomPeerId(): String =
    val alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"
    val random = new SecureRandom()
    // A client tag, as the common peer ID convention suggests, then random characters.
    "-SC0001-" + Seq.fill(12)(alphabet.charAt(random.nextInt(alphabet.length))).mkString
