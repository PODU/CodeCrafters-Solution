package codecrafters_redis

import scala.collection.mutable

final case class StreamId(millis: Long, sequence: Long) extends Ordered[StreamId] {
  def compare(other: StreamId): Int = {
    val byTime = java.lang.Long.compare(millis, other.millis)
    if (byTime != 0) byTime else java.lang.Long.compare(sequence, other.sequence)
  }

  override def toString: String = s"$millis-$sequence"
}

object StreamId {
  val Zero: StreamId = StreamId(0, 0)
  val Max: StreamId = StreamId(Long.MaxValue, Long.MaxValue)
}

final case class StreamEntry(id: StreamId, fields: Vector[String])

final class RedisStream {
  val entries: mutable.ArrayBuffer[StreamEntry] = mutable.ArrayBuffer.empty
  var lastId: StreamId = StreamId.Zero
}

final class StreamCommands(db: Database) {
  import StreamCommands.*

  def register(handlers: mutable.Map[String, Handler]): Unit = {
    handlers("XADD") = add
    handlers("XRANGE") = range
    handlers("XREAD") = read
  }

  private def add(client: Client, args: Args): Array[Byte] = {
    val key = args(1)
    val fields = args.drop(3)
    if (args.size < 3 || fields.isEmpty || fields.size % 2 != 0) throw new IndexOutOfBoundsException()

    val existing = db.typed[RedisStream](key)
    // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
    val id = nextId(args(2), existing.fold(StreamId.Zero)(_.lastId))
    val stream = existing.getOrElse {
      val created = new RedisStream
      db.put(key, created)
      created
    }
    stream.entries += StreamEntry(id, fields)
    stream.lastId = id
    db.touch(key)
    Resp.bulk(id.toString)
  }

  private def range(client: Client, args: Args): Array[Byte] = {
    val stream = db.typed[RedisStream](args(1))
    val start = parseBound(args(2), isEnd = false)
    val end = parseBound(args(3), isEnd = true)
    stream.fold(Resp.EmptyArray) { s =>
      Resp.array(s.entries.toSeq.filter(e => e.id >= start && e.id <= end).map(encode))
    }
  }

  // XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ...
  private def read(client: Client, args: Args): Array[Byte] = {
    var blockMillis: Option[Long] = None
    var streamsAt = -1
    var i = 1
    while (i < args.size && streamsAt < 0) {
      args(i).toUpperCase match {
        case "BLOCK" =>
          i += 1
          blockMillis = Some(args(i).toLong)
        case "COUNT" => i += 1 // accepted, but we always return everything
        case "STREAMS" => streamsAt = i
        case _ => throw new CommandError("ERR syntax error")
      }
      i += 1
    }
    val rest = args.size - streamsAt - 1
    if (streamsAt < 0 || rest == 0 || rest % 2 != 0) {
      throw new CommandError("ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.")
    }

    val count = rest / 2
    val keys = args.slice(streamsAt + 1, streamsAt + 1 + count)
    val after = keys.indices.map { i =>
      val id = args(streamsAt + 1 + count + i)
      // $ = only new entries, so pin it to the current last ID.
      if (id == "$") db.typed[RedisStream](keys(i)).fold(StreamId.Zero)(_.lastId) else parseBound(id, isEnd = false)
    }

    val deadline = blockMillis match {
      case Some(ms) if ms != 0 => System.currentTimeMillis() + ms
      case _ => Long.MaxValue
    }
    try {
      var reply: Array[Byte] = null
      while (reply == null) {
        val found = newEntries(keys, after)
        if (found.nonEmpty) reply = Resp.array(found)
        else if (blockMillis.isEmpty || (deadline != Long.MaxValue && deadline - System.currentTimeMillis() <= 0))
          reply = Resp.NullArray
        else db.awaitChange(deadline)
      }
      reply
    } catch {
      case _: InterruptedException =>
        Thread.currentThread().interrupt()
        Resp.NullArray
    }
  }

  private def newEntries(keys: Seq[String], after: Seq[StreamId]): Seq[Array[Byte]] =
    keys.indices.flatMap { i =>
      db.typed[RedisStream](keys(i)).flatMap { stream =>
        val entries = stream.entries.toSeq.filter(_.id > after(i)).map(encode)
        if (entries.isEmpty) None else Some(Resp.array(Seq(Resp.bulk(keys(i)), Resp.array(entries))))
      }
    }
}

object StreamCommands {
  // 5-3, 5-* or *
  private def nextId(requested: String, last: StreamId): StreamId = {
    val id =
      if (requested == "*") {
        val millis = math.max(System.currentTimeMillis(), last.millis)
        StreamId(millis, if (millis == last.millis) last.sequence + 1 else 0L)
      } else {
        val dash = requested.indexOf('-')
        val millis = parsePart(if (dash < 0) requested else requested.substring(0, dash))
        val sequence = if (dash < 0) "0" else requested.substring(dash + 1)
        if (sequence == "*") {
          // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
          StreamId(millis, if (millis == last.millis) last.sequence + 1 else if (millis == 0) 1L else 0L)
        } else StreamId(millis, parsePart(sequence))
      }

    if (id == StreamId.Zero) throw new CommandError("ERR The ID specified in XADD must be greater than 0-0")
    if (id <= last) throw new CommandError("ERR The ID specified in XADD is equal or smaller than the target stream top item")
    id
  }

  // - and + are the extremes; a bare time covers all of its sequences.
  private def parseBound(text: String, isEnd: Boolean): StreamId = text match {
    case "-" => StreamId.Zero
    case "+" => StreamId.Max
    case _ =>
      val dash = text.indexOf('-')
      if (dash < 0) StreamId(parsePart(text), if (isEnd) Long.MaxValue else 0L)
      else StreamId(parsePart(text.substring(0, dash)), parsePart(text.substring(dash + 1)))
  }

  private def parsePart(text: String): Long =
    text.toLongOption.filter(_ >= 0)
      .getOrElse(throw new CommandError("ERR Invalid stream ID specified as stream command argument"))

  private def encode(entry: StreamEntry): Array[Byte] =
    Resp.array(Seq(Resp.bulk(entry.id.toString), Resp.bulkArray(entry.fields)))
}
