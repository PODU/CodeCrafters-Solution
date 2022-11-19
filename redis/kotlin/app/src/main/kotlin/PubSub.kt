import java.security.MessageDigest

class PubSub {
    private val subscribers = HashMap<String, LinkedHashSet<Client>>()

    fun register(handlers: MutableMap<String, Handler>) {
        handlers["SUBSCRIBE"] = ::subscribe
        handlers["UNSUBSCRIBE"] = ::unsubscribe
        handlers["PUBLISH"] = ::publish
    }

    /** One confirmation per channel, all sent back together. */
    private fun subscribe(client: Client, args: List<String>): ByteArray {
        val channels = args.subList(1, args.size)
        if (channels.isEmpty()) throw IndexOutOfBoundsException()
        val confirmations = channels.map { channel ->
            client.channels.add(channel)
            subscribers.getOrPut(channel) { LinkedHashSet() }.add(client)
            confirmation("subscribe", channel, client)
        }
        return Resp.concat(*confirmations.toTypedArray())
    }

    private fun unsubscribe(client: Client, args: List<String>): ByteArray {
        // With no channels named, it means every channel we're in.
        val channels = if (args.size > 1) args.subList(1, args.size) else client.channels.toList()
        if (channels.isEmpty()) {
            return Resp.array(listOf(Resp.bulk("unsubscribe"), Resp.NULL_BULK, Resp.integer(0)))
        }
        val confirmations = channels.map { channel ->
            leave(client, channel)
            confirmation("unsubscribe", channel, client)
        }
        return Resp.concat(*confirmations.toTypedArray())
    }

    private fun publish(client: Client, args: List<String>): ByteArray {
        val channel = args[1]
        val listeners = subscribers[channel] ?: emptySet<Client>()
        val message = Resp.bulkArray(listOf("message", channel, args[2]))
        listeners.forEach { it.send(message) }
        return Resp.integer(listeners.size)
    }

    fun unsubscribeAll(client: Client) {
        client.channels.toList().forEach { leave(client, it) }
    }

    private fun leave(client: Client, channel: String) {
        client.channels.remove(channel)
        val listeners = subscribers[channel] ?: return
        listeners.remove(client)
        if (listeners.isEmpty()) subscribers.remove(channel)
    }

    private fun confirmation(kind: String, channel: String, client: Client): ByteArray =
        Resp.array(listOf(Resp.bulk(kind), Resp.bulk(channel), Resp.integer(client.channels.size)))
}

/** Users, their passwords, and AUTH. */
class Acl {
    private class User {
        // volatile because new connections read it without taking the database lock
        @Volatile
        var noPassword = false
        val passwordHashes = ArrayList<String>()
    }

    // Out of the box the default user needs no password, so everyone gets in.
    private val users = hashMapOf("default" to User().apply { noPassword = true })

    /** Whether a brand new connection starts out logged in. */
    fun passwordlessLogin(): Boolean = users.getValue("default").noPassword

    fun register(handlers: MutableMap<String, Handler>) {
        handlers["ACL"] = ::acl
        handlers["AUTH"] = ::auth
    }

    private fun acl(client: Client, args: List<String>): ByteArray = when (args[1].uppercase()) {
        "WHOAMI" -> Resp.bulk(client.username)
        "GETUSER" -> describe(args[2])
        "SETUSER" -> {
            val user = users.getOrPut(args[2]) { User() }
            args.subList(3, args.size).forEach { applyRule(user, it) }
            Resp.OK
        }
        else -> throw CommandError("ERR unknown subcommand '${args[1]}'")
    }

    private fun describe(name: String): ByteArray {
        val user = users[name] ?: return Resp.NULL_BULK
        return Resp.array(
            listOf(
                Resp.bulk("flags"), Resp.bulkArray(if (user.noPassword) listOf("nopass") else emptyList()),
                Resp.bulk("passwords"), Resp.bulkArray(user.passwordHashes),
            )
        )
    }

    private fun applyRule(user: User, rule: String) {
        when {
            rule.startsWith(">") -> {
                user.passwordHashes.add(sha256(rule.substring(1)))
                user.noPassword = false
            }
            rule.startsWith("<") -> user.passwordHashes.remove(sha256(rule.substring(1)))
            rule.equals("nopass", ignoreCase = true) -> {
                user.noPassword = true
                user.passwordHashes.clear()
            }
            rule.equals("resetpass", ignoreCase = true) -> {
                user.noPassword = false
                user.passwordHashes.clear()
            }
            rule.equals("on", ignoreCase = true) || rule.equals("off", ignoreCase = true) -> {}
            else -> throw CommandError("ERR Error in ACL SETUSER modifier '$rule': Syntax error")
        }
    }

    /** AUTH password, or AUTH username password. */
    private fun auth(client: Client, args: List<String>): ByteArray {
        if (args.size < 2) throw IndexOutOfBoundsException()
        val name = if (args.size > 2) args[1] else "default"
        val password = args.last()
        val user = users[name]
        if (user == null || !(user.noPassword || sha256(password) in user.passwordHashes)) {
            return Resp.error("WRONGPASS invalid username-password pair or user is disabled.")
        }
        client.authenticated = true
        client.username = name
        return Resp.OK
    }

    // Like Redis, we only ever keep the hash of a password, never the password itself.
    private fun sha256(text: String): String =
        MessageDigest.getInstance("SHA-256").digest(Resp.bytes(text)).joinToString("") { "%02x".format(it.toInt() and 0xff) }
}
