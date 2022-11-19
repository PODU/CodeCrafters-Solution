import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock

/**
 * The keyspace. Like real Redis, only one command runs at a time: callers hold
 * [lock]. Blocking commands wait on [changed], and every change signals it so
 * that they can check again.
 */
class Database {
    val lock = ReentrantLock()
    private val changed = lock.newCondition()

    private val values = HashMap<String, Any>()
    private val expiresAt = HashMap<String, Long>()

    // Bumped on every change to a key. WATCH remembers these, and EXEC compares.
    private val versions = HashMap<String, Long>()

    /** The value, or null if the key is missing or has expired. */
    operator fun get(key: String): Any? {
        val deadline = expiresAt[key]
        if (deadline != null && deadline <= System.currentTimeMillis()) {
            values.remove(key)
            expiresAt.remove(key)
        }
        return values[key]
    }

    /** Same as get(key), but complains if the key holds some other kind of value. */
    inline fun <reified T> typed(key: String): T? {
        val value = get(key) ?: return null
        return value as? T ?: throw CommandError.wrongType()
    }

    /** Stores a value and leaves any expiry alone. SET clears it separately. */
    fun put(key: String, value: Any) {
        values[key] = value
        touch(key)
    }

    fun expireAt(key: String, deadline: Long?) {
        if (deadline == null) expiresAt.remove(key) else expiresAt[key] = deadline
    }

    fun remove(key: String): Boolean {
        val existed = get(key) != null
        values.remove(key)
        expiresAt.remove(key)
        if (existed) touch(key)
        return existed
    }

    /** Call after changing a value in place, like pushing onto a list. */
    fun touch(key: String) {
        versions[key] = version(key) + 1
        wakeWaiters()
    }

    fun wakeWaiters() = changed.signalAll()

    /**
     * Waits for a change, releasing the lock meanwhile. A deadline of
     * Long.MAX_VALUE means wait forever. The caller must hold the lock.
     */
    fun awaitChange(deadline: Long) {
        if (deadline == Long.MAX_VALUE) {
            changed.await()
        } else {
            val remaining = deadline - System.currentTimeMillis()
            if (remaining > 0) changed.await(remaining, TimeUnit.MILLISECONDS)
        }
    }

    fun version(key: String): Long = versions[key] ?: 0L

    fun keys(): List<String> = values.keys.toList().filter { get(it) != null }

    fun typeOf(key: String): String = when (get(key)) {
        null -> "none"
        is String -> "string"
        is MutableList<*> -> "list"
        is SortedSet -> "zset"
        is Stream -> "stream"
        else -> "unknown"
    }
}
