import java.nio.file.Path
import kotlin.concurrent.withLock

/** The encoded reply, or null when nothing should be sent back. */
typealias Handler = (Client, List<String>) -> ByteArray?

/** Routes each command to its handler, after the checks that apply to all of them. */
class Commands(val db: Database, val config: Config) {
    val acl = Acl()
    val replication = Replication(db, config)
    private val pubSub = PubSub()
    private val handlers = HashMap<String, Handler>()
    private var aof: Aof? = null

    // While replaying the AOF, writes must not be appended to it all over again.
    private var replaying = false

    init {
        ServerCommands(config, replication).register(handlers)
        StringCommands(db).register(handlers)
        BitmapCommands(db).register(handlers)
        ListCommands(db, ::recordWrite).register(handlers)
        StreamCommands(db).register(handlers)
        SortedSetCommands(db).register(handlers)
        GeoCommands(db).register(handlers)
        pubSub.register(handlers)
        acl.register(handlers)
        replication.register(handlers)
    }

    /** Loads the AOF when it's switched on, and the RDB snapshot otherwise. */
    fun restorePersistedData() {
        if (config.appendOnly) {
            val replayer = Client(null, true)
            replaying = true
            aof = Aof.open(config) { command -> db.lock.withLock { execute(replayer, command) } }
            replaying = false
        } else {
            db.lock.withLock { Rdb.load(Path.of(config["dir"]!!, config["dbfilename"]!!), db) }
        }
    }

    fun loadSnapshot(snapshot: ByteArray) {
        db.lock.withLock { Rdb.load(snapshot, db) }
    }

    fun handle(client: Client, args: List<String>): ByteArray? {
        val name = args[0].uppercase()

        if (!client.authenticated && name != "AUTH") {
            return Resp.error("NOAUTH Authentication required.")
        }
        if (client.isSubscribed && name !in ALLOWED_WHILE_SUBSCRIBED) {
            return Resp.error(
                "ERR Can't execute '${args[0].lowercase()}': only (P|S)SUBSCRIBE / " +
                    "(P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context"
            )
        }

        when (name) {
            "MULTI" -> {
                if (client.inTransaction) return Resp.error("ERR MULTI calls can not be nested")
                client.queuedCommands = ArrayList()
                client.transactionRejected = false
                return Resp.OK
            }
            "EXEC" -> return exec(client)
            "DISCARD" -> {
                if (!client.inTransaction) return Resp.error("ERR DISCARD without MULTI")
                client.queuedCommands = null
                client.watchedVersions.clear()
                return Resp.OK
            }
            "WATCH" -> return watch(client, args)
            "UNWATCH" -> {
                client.watchedVersions.clear()
                return Resp.OK
            }
        }

        val queue = client.queuedCommands
        if (queue != null) {
            if (name !in handlers) {
                // Redis refuses the whole transaction once a command in it can't even be queued.
                client.transactionRejected = true
                return Resp.error("ERR unknown command '${args[0]}'")
            }
            queue.add(args)
            return Resp.simple("QUEUED")
        }
        return db.lock.withLock { execute(client, args) }
    }

    /** Commands from our master: no auth, no transactions, and the caller decides what to reply. */
    fun executeFromMaster(master: Client, args: List<String>) {
        db.lock.withLock { execute(master, args) }
    }

    fun disconnected(client: Client) {
        db.lock.withLock {
            pubSub.unsubscribeAll(client)
            replication.forget(client)
        }
    }

    private fun watch(client: Client, args: List<String>): ByteArray {
        if (client.inTransaction) return Resp.error("ERR WATCH inside MULTI is not allowed")
        if (args.size < 2) return Resp.error("ERR wrong number of arguments for 'watch' command")
        db.lock.withLock {
            for (key in args.subList(1, args.size)) client.watchedVersions[key] = db.version(key)
        }
        return Resp.OK
    }

    private fun exec(client: Client): ByteArray {
        val queued = client.queuedCommands ?: return Resp.error("ERR EXEC without MULTI")
        client.queuedCommands = null
        if (client.transactionRejected) {
            client.watchedVersions.clear()
            return Resp.error("EXECABORT Transaction discarded because of previous errors.")
        }

        return db.lock.withLock {
            // Any change to a watched key since WATCH, even setting it back to the
            // same value, means the transaction was built on stale data.
            val stale = client.watchedVersions.any { (key, version) -> db.version(key) != version }
            client.watchedVersions.clear()
            if (stale) {
                Resp.NULL_ARRAY
            } else {
                Resp.array(queued.map { execute(client, it) ?: Resp.NULL_BULK })
            }
        }
    }

    /** Runs a single command. The caller must hold the database lock. */
    private fun execute(client: Client, args: List<String>): ByteArray? {
        val name = args[0].uppercase()
        val handler = handlers[name] ?: return Resp.error("ERR unknown command '${args[0]}'")

        val reply = try {
            handler(client, args)
        } catch (e: CommandError) {
            return Resp.error(e.message ?: "ERR")
        } catch (e: IndexOutOfBoundsException) {
            return Resp.error("ERR wrong number of arguments for '${name.lowercase()}' command")
        } catch (e: NumberFormatException) {
            return Resp.error("ERR value is not an integer or out of range")
        } catch (e: IllegalArgumentException) {
            // subList(from, to) with from > to: too few arguments.
            return Resp.error("ERR wrong number of arguments for '${name.lowercase()}' command")
        }

        if (name in WRITES && !Resp.isError(reply)) recordWrite(args)
        return reply
    }

    /** Hands a write to the AOF and to any replicas. */
    private fun recordWrite(command: List<String>) {
        if (replaying) return
        aof?.append(command)
        replication.propagate(command)
    }

    companion object {
        /** These change data, so they get copied to replicas and the AOF. */
        private val WRITES = setOf(
            "SET", "DEL", "INCR", "RPUSH", "LPUSH", "LPOP", "XADD",
            "ZADD", "ZREM", "GEOADD", "SETBIT", "BITOP",
        )

        private val ALLOWED_WHILE_SUBSCRIBED = setOf(
            "SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET",
        )
    }
}
