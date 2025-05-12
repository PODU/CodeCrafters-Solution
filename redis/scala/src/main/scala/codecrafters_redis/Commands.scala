package codecrafters_redis

import java.nio.file.Path
import scala.collection.mutable

// null reply means send nothing back.
type Handler = (Client, Args) => Array[Byte]

final class Commands(val db: Database, val config: Config) {
  val acl = new Acl
  val replication = new Replication(db, config)
  private val pubSub = new PubSub
  private val handlers = mutable.HashMap.empty[String, Handler]
  private var aof: Option[Aof] = None

  // While replaying the AOF, writes must not be appended to it all over again.
  private var replaying = false

  new ServerCommands(config, replication).register(handlers)
  new StringCommands(db).register(handlers)
  new BitmapCommands(db).register(handlers)
  new ListCommands(db, recordWrite).register(handlers)
  new StreamCommands(db).register(handlers)
  new SortedSetCommands(db).register(handlers)
  new GeoCommands(db).register(handlers)
  pubSub.register(handlers)
  acl.register(handlers)
  replication.register(handlers)

  def restorePersistedData(): Unit = {
    if (config.appendOnly) {
      val replayer = new Client(null, true)
      replaying = true
      aof = Some(Aof.open(config, command => db.lock.synchronized { execute(replayer, command); () }))
      replaying = false
    } else {
      db.lock.synchronized {
        Rdb.load(Path.of(config("dir"), config("dbfilename")), db)
      }
    }
  }

  def loadSnapshot(snapshot: Array[Byte]): Unit = db.lock.synchronized { Rdb.load(snapshot, db) }

  def handle(client: Client, args: Args): Array[Byte] = {
    val name = args(0).toUpperCase

    if (!client.authenticated && name != "AUTH") return Resp.error("NOAUTH Authentication required.")
    if (client.isSubscribed && !Commands.AllowedWhileSubscribed.contains(name)) {
      return Resp.error(
        s"ERR Can't execute '${args(0).toLowerCase}': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context"
      )
    }

    name match {
      case "MULTI" =>
        if (client.inTransaction) return Resp.error("ERR MULTI calls can not be nested")
        client.queuedCommands = Some(mutable.ArrayBuffer.empty)
        client.transactionRejected = false
        return Resp.OK
      case "EXEC" => return exec(client)
      case "DISCARD" =>
        if (!client.inTransaction) return Resp.error("ERR DISCARD without MULTI")
        client.queuedCommands = None
        client.watchedVersions.clear()
        return Resp.OK
      case "WATCH" => return watch(client, args)
      case "UNWATCH" =>
        client.watchedVersions.clear()
        return Resp.OK
      case _ => ()
    }

    client.queuedCommands match {
      case Some(queue) =>
        if (!handlers.contains(name)) {
          // Redis refuses the whole transaction once a command in it can't even be queued.
          client.transactionRejected = true
          Resp.error(s"ERR unknown command '${args(0)}'")
        } else {
          queue += args
          Resp.simple("QUEUED")
        }
      case None => db.lock.synchronized { execute(client, args) }
    }
  }

  // From our master: no auth, no transactions; the caller decides what to reply.
  def executeFromMaster(master: Client, args: Args): Unit = db.lock.synchronized { execute(master, args); () }

  def disconnected(client: Client): Unit = db.lock.synchronized {
    pubSub.unsubscribeAll(client)
    replication.forget(client)
  }

  private def watch(client: Client, args: Args): Array[Byte] = {
    if (client.inTransaction) return Resp.error("ERR WATCH inside MULTI is not allowed")
    if (args.size < 2) return Resp.error("ERR wrong number of arguments for 'watch' command")
    db.lock.synchronized {
      args.drop(1).foreach(key => client.watchedVersions(key) = db.version(key))
    }
    Resp.OK
  }

  private def exec(client: Client): Array[Byte] = client.queuedCommands match {
    case None => Resp.error("ERR EXEC without MULTI")
    case Some(queued) =>
      client.queuedCommands = None
      if (client.transactionRejected) {
        client.watchedVersions.clear()
        Resp.error("EXECABORT Transaction discarded because of previous errors.")
      } else {
        db.lock.synchronized {
          // Any change to a watched key since WATCH, even setting it back to the
          // same value, means the transaction was built on stale data.
          val stale = client.watchedVersions.exists { case (key, version) => db.version(key) != version }
          client.watchedVersions.clear()
          if (stale) Resp.NullArray
          else Resp.array(queued.toSeq.map(command => Option(execute(client, command)).getOrElse(Resp.NullBulk)))
        }
      }
  }

  // Caller must hold db.lock.
  private def execute(client: Client, args: Args): Array[Byte] = {
    val name = args(0).toUpperCase
    handlers.get(name) match {
      case None => Resp.error(s"ERR unknown command '${args(0)}'")
      case Some(handler) =>
        val reply =
          try handler(client, args)
          catch {
            case e: CommandError => return Resp.error(e.getMessage)
            case _: IndexOutOfBoundsException =>
              return Resp.error(s"ERR wrong number of arguments for '${name.toLowerCase}' command")
            case _: NumberFormatException => return Resp.error("ERR value is not an integer or out of range")
          }
        if (Commands.Writes.contains(name) && !Resp.isError(reply)) recordWrite(args)
        reply
    }
  }

  private def recordWrite(command: Args): Unit = {
    if (!replaying) {
      aof.foreach(_.append(command))
      replication.propagate(command)
    }
  }
}

object Commands {
  // Copied to replicas and the AOF.
  private val Writes = Set(
    "SET", "DEL", "INCR", "RPUSH", "LPUSH", "LPOP", "XADD", "ZADD", "ZREM", "GEOADD", "SETBIT", "BITOP"
  )

  private val AllowedWhileSubscribed =
    Set("SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET")
}

final class ServerCommands(config: Config, replication: Replication) {
  def register(handlers: mutable.Map[String, Handler]): Unit = {
    handlers("PING") = ping
    handlers("ECHO") = (_, args) => Resp.bulk(args(1))
    handlers("CONFIG") = configGet
    handlers("INFO") = (_, _) => Resp.bulk(replication.info)
    // redis-cli asks for command docs when it connects. An empty answer keeps it happy.
    handlers("COMMAND") = (_, _) => Resp.EmptyArray
  }

  private def ping(client: Client, args: Args): Array[Byte] =
    if (client.isSubscribed) Resp.bulkArray(Seq("pong", if (args.size > 1) args(1) else ""))
    else if (args.size > 1) Resp.bulk(args(1))
    else Resp.simple("PONG")

  private def configGet(client: Client, args: Args): Array[Byte] = {
    if (!args(1).equalsIgnoreCase("GET")) throw new CommandError(s"ERR CONFIG subcommand '${args(1)}' isn't supported")
    Resp.bulkArray(args.drop(2).flatMap(name => config.get(name).toSeq.flatMap(value => Seq(name, value))))
  }
}
