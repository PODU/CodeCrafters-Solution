package codecrafters_redis

import scala.collection.mutable

// Wrapped so TYPE / WRONGTYPE can tell it apart from other buffers.
final class RedisList {
  val items: mutable.ArrayBuffer[String] = mutable.ArrayBuffer.empty
}

final class ListCommands(db: Database, writeLog: Args => Unit) {
  // Clients blocked in BLPOP, per key, in the order they started waiting.
  // Whoever has waited longest gets the next element.
  private val waiting = mutable.HashMap.empty[String, mutable.ArrayDeque[AnyRef]]

  def register(handlers: mutable.Map[String, Handler]): Unit = {
    handlers("RPUSH") = (_, args) => push(args, atFront = false)
    handlers("LPUSH") = (_, args) => push(args, atFront = true)
    handlers("LRANGE") = range
    handlers("LLEN") = (_, args) => Resp.integer(listAt(args(1)).fold(0)(_.items.size).toLong)
    handlers("LPOP") = pop
    handlers("BLPOP") = blockingPop
  }

  private def push(args: Args, atFront: Boolean): Array[Byte] = {
    val key = args(1)
    val values = args.drop(2)
    if (values.isEmpty) throw new IndexOutOfBoundsException()

    val list = listAt(key).getOrElse {
      val created = new RedisList
      db.put(key, created)
      created
    }
    // LPUSH a b c gives c b a, like Redis.
    if (atFront) list.items.prependAll(values.reverseIterator) else list.items.appendAll(values)
    db.touch(key)
    Resp.integer(list.items.size.toLong)
  }

  private def range(client: Client, args: Args): Array[Byte] = listAt(args(1)) match {
    case None => Resp.EmptyArray
    case Some(list) =>
      ListCommands.resolveRange(args(2).toLong, args(3).toLong, list.items.size) match {
        case None => Resp.EmptyArray
        case Some((start, stop)) => Resp.bulkArray(list.items.slice(start, stop + 1))
      }
  }

  private def pop(client: Client, args: Args): Array[Byte] = {
    val key = args(1)
    val list = listAt(key)
    if (args.size < 3) Resp.bulk(list.map(removeFirst(key, _, 1).head))
    else {
      val count = args(2).toInt
      if (count < 0) throw new CommandError("ERR value is out of range, must be positive")
      list.fold(Resp.NullArray)(l => Resp.bulkArray(removeFirst(key, l, count)))
    }
  }

  private def blockingPop(client: Client, args: Args): Array[Byte] = {
    if (args.size < 3) throw new IndexOutOfBoundsException()
    val keys = args.slice(1, args.size - 1)
    val seconds = args.last.toDoubleOption.getOrElse(throw new CommandError("ERR timeout is not a float or out of range"))
    if (seconds < 0) throw new CommandError("ERR timeout is negative")

    val ticket = new Object
    keys.foreach(key => waiting.getOrElseUpdate(key, mutable.ArrayDeque.empty).append(ticket))
    val deadline =
      if (seconds == 0) Long.MaxValue else System.currentTimeMillis() + math.ceil(seconds * 1000).toLong
    try {
      var reply: Array[Byte] = null
      while (reply == null) {
        val ready = keys.find { key =>
          listAt(key).isDefined && waiting.get(key).flatMap(_.headOption).exists(_ eq ticket)
        }
        ready match {
          case Some(key) =>
            val value = removeFirst(key, listAt(key).get, 1).head
            // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
            writeLog(Vector("LPOP", key))
            reply = Resp.bulkArray(Seq(key, value))
          case None =>
            if (deadline != Long.MaxValue && deadline - System.currentTimeMillis() <= 0) reply = Resp.NullArray
            else db.awaitChange(deadline)
        }
      }
      reply
    } catch {
      case _: InterruptedException =>
        Thread.currentThread().interrupt()
        Resp.NullArray
    } finally {
      for (key <- keys; queue <- waiting.get(key)) {
        queue.filterInPlace(_ ne ticket)
        if (queue.isEmpty) waiting.remove(key)
      }
      db.wakeWaiters() // the next client in line may be able to go now
    }
  }

  private def removeFirst(key: String, list: RedisList, count: Int): Seq[String] = {
    val taken = list.items.take(count).toVector
    list.items.remove(0, taken.size)
    // Redis never keeps an empty list around.
    if (list.items.isEmpty) db.remove(key) else db.touch(key)
    taken
  }

  private def listAt(key: String): Option[RedisList] = db.typed[RedisList](key)
}

object ListCommands {
  // Redis-style inclusive indexes, negatives counting from the end. None = empty range.
  def resolveRange(start: Long, stop: Long, length: Int): Option[(Int, Int)] = {
    val from = if (start < 0) math.max(0L, length + start) else start
    val to = math.min(if (stop < 0) length + stop else stop, length - 1L)
    if (from >= length || from > to) None else Some((from.toInt, to.toInt))
  }
}
