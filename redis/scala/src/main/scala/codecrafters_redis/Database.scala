package codecrafters_redis

import java.io.{IOException, OutputStream}
import java.nio.file.Path
import scala.collection.mutable
import scala.reflect.ClassTag

// The message goes back to the client verbatim as an error reply.
final class CommandError(message: String) extends RuntimeException(message, null, false, false)

object CommandError {
  def wrongType(): CommandError = new CommandError("WRONGTYPE Operation against a key holding the wrong kind of value")
}

// Any --name value flag lands here and is visible to CONFIG GET.
final class Config private () {
  private val values = mutable.LinkedHashMap[String, String](
    "port" -> "6379",
    "dir" -> Path.of("").toAbsolutePath.toString,
    "dbfilename" -> "dump.rdb",
    "appendonly" -> "no",
    "appenddirname" -> "appendonlydir",
    "appendfilename" -> "appendonly.aof",
    "appendfsync" -> "everysec"
  )

  def get(name: String): Option[String] = values.get(name.toLowerCase)

  def apply(name: String): String = values(name.toLowerCase)

  def port: Int = values("port").toInt

  def appendOnly: Boolean = values("appendonly").equalsIgnoreCase("yes")

  // "host port"
  def replicaOf: Option[String] = values.get("replicaof")
}

object Config {
  def fromArgs(args: Array[String]): Config = {
    val config = new Config
    args.grouped(2).foreach {
      case Array(name, value) if name.startsWith("--") => config.values(name.substring(2).toLowerCase) = value
      case _ => ()
    }
    config
  }
}

// out is null for internal clients, e.g. AOF replay.
final class Client(out: OutputStream, @volatile var authenticated: Boolean) {
  var username = "default"

  // None outside MULTI.
  var queuedCommands: Option[mutable.ArrayBuffer[Args]] = None

  // Something in MULTI couldn't be queued, so EXEC will abort.
  var transactionRejected = false

  // key -> version at WATCH time
  val watchedVersions: mutable.Map[String, Long] = mutable.HashMap.empty

  val channels: mutable.LinkedHashSet[String] = mutable.LinkedHashSet.empty

  // Replica's last REPLCONF ACK offset.
  @volatile var acknowledgedOffset = 0L

  def inTransaction: Boolean = queuedCommands.isDefined

  def isSubscribed: Boolean = channels.nonEmpty

  // Synchronized: other connections write here too (PUBLISH, replication).
  def send(data: Array[Byte]): Unit = synchronized {
    if (out != null) {
      try {
        out.write(data)
        out.flush()
      } catch {
        case _: IOException => // the reading side will notice and clean up
      }
    }
  }
}

// Like real Redis, one command at a time: callers hold `lock`. Blocking
// commands wait on it, and every change does notifyAll so they re-check.
final class Database {
  val lock = new Object

  private val values = mutable.HashMap.empty[String, AnyRef]
  private val expiresAt = mutable.HashMap.empty[String, Long]

  // Bumped on every change to a key. WATCH remembers these, and EXEC compares.
  private val versions = mutable.HashMap.empty[String, Long]

  def get(key: String): Option[AnyRef] = {
    expiresAt.get(key).foreach { deadline =>
      if (deadline <= System.currentTimeMillis()) {
        values.remove(key)
        expiresAt.remove(key)
      }
    }
    values.get(key)
  }

  // Throws WRONGTYPE if the key holds something else.
  def typed[T <: AnyRef](key: String)(using tag: ClassTag[T]): Option[T] = get(key).map {
    case value: T => value
    case _ => throw CommandError.wrongType()
  }

  // Leaves any expiry alone; SET clears it separately.
  def put(key: String, value: AnyRef): Unit = {
    values(key) = value
    touch(key)
  }

  def expireAt(key: String, deadline: Option[Long]): Unit = deadline match {
    case Some(at) => expiresAt(key) = at
    case None => expiresAt.remove(key)
  }

  def remove(key: String): Boolean = {
    val existed = get(key).isDefined
    values.remove(key)
    expiresAt.remove(key)
    if (existed) touch(key)
    existed
  }

  // Call after mutating a value in place, e.g. pushing onto a list.
  def touch(key: String): Unit = {
    versions(key) = version(key) + 1
    wakeWaiters()
  }

  def wakeWaiters(): Unit = lock.notifyAll()

  // Hold the lock. Long.MaxValue waits forever.
  def awaitChange(deadline: Long): Unit = {
    if (deadline == Long.MaxValue) lock.wait()
    else {
      val left = deadline - System.currentTimeMillis()
      if (left > 0) lock.wait(left)
    }
  }

  def version(key: String): Long = versions.getOrElse(key, 0L)

  def keys: Seq[String] = values.keys.toVector.filter(get(_).isDefined)

  def typeOf(key: String): String = get(key) match {
    case None => "none"
    case Some(_: String) => "string"
    case Some(_: RedisList) => "list"
    case Some(_: SortedSet) => "zset"
    case Some(_: RedisStream) => "stream"
    case Some(_) => "unknown"
  }
}
