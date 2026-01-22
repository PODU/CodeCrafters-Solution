import java.net.URLDecoder
import java.util.HexFormat

/** A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url> */
class Magnet(val infoHash: ByteArray, val name: String?, val trackerUrl: String?) {
    companion object {
        private const val PREFIX = "magnet:?"
        private const val HASH_PREFIX = "urn:btih:"

        fun parse(link: String): Magnet {
            require(link.startsWith(PREFIX)) { "not a magnet link: $link" }
            var infoHash: ByteArray? = null
            var name: String? = null
            var tracker: String? = null
            for (parameter in link.removePrefix(PREFIX).split('&')) {
                val equals = parameter.indexOf('=')
                if (equals < 0) continue
                val key = parameter.substring(0, equals)
                val value = URLDecoder.decode(parameter.substring(equals + 1), Charsets.UTF_8)
                when (key) {
                    "xt" -> if (value.startsWith(HASH_PREFIX)) {
                        infoHash = HexFormat.of().parseHex(value.removePrefix(HASH_PREFIX))
                    }
                    "dn" -> name = value
                    "tr" -> if (tracker == null) tracker = value // we only use the first tracker
                }
            }
            return Magnet(
                infoHash ?: throw IllegalArgumentException("magnet link has no xt=urn:btih: info hash"),
                name,
                tracker,
            )
        }
    }
}
