import kotlin.math.asin
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Locations live in an ordinary sorted set. Each score is a 52-bit geohash made
 * by interleaving the bits of the latitude and longitude, so places that are
 * close together tend to get scores that are close together.
 */
class GeoCommands(private val db: Database) {
    fun register(handlers: MutableMap<String, Handler>) {
        handlers["GEOADD"] = ::add
        handlers["GEOPOS"] = ::position
        handlers["GEODIST"] = ::distance
        handlers["GEOSEARCH"] = ::search
    }

    private fun add(client: Client, args: List<String>): ByteArray {
        val key = args[1]
        val triples = args.subList(2, args.size)
        if (triples.isEmpty() || triples.size % 3 != 0) throw IndexOutOfBoundsException()

        val scores = (0 until triples.size / 3).map {
            val longitude = parseCoordinate(triples[it * 3])
            val latitude = parseCoordinate(triples[it * 3 + 1])
            if (longitude < MIN_LONGITUDE || longitude > MAX_LONGITUDE ||
                latitude < MIN_LATITUDE || latitude > MAX_LATITUDE
            ) {
                throw CommandError(
                    String.format(java.util.Locale.ROOT, "ERR invalid longitude,latitude pair %f,%f", longitude, latitude)
                )
            }
            encode(longitude, latitude)
        }

        val set = db.typed<SortedSet>(key) ?: SortedSet().also { db.put(key, it) }
        val added = scores.indices.count { set.add(triples[it * 3 + 2], scores[it].toDouble()) }
        db.touch(key)
        return Resp.integer(added)
    }

    private fun position(client: Client, args: List<String>): ByteArray {
        val set = db.typed<SortedSet>(args[1])
        return Resp.array(args.subList(2, args.size).map { member ->
            val score = set?.score(member)
            if (score == null) {
                Resp.NULL_ARRAY
            } else {
                val (longitude, latitude) = decode(score.toLong())
                Resp.bulkArray(listOf(SortedSetCommands.formatNumber(longitude), SortedSetCommands.formatNumber(latitude)))
            }
        })
    }

    private fun distance(client: Client, args: List<String>): ByteArray {
        val set = db.typed<SortedSet>(args[1])
        val unit = if (args.size > 4) metresPer(args[4]) else 1.0
        val first = set?.score(args[2])
        val second = set?.score(args[3])
        if (first == null || second == null) return Resp.NULL_BULK
        val metres = haversine(decode(first.toLong()), decode(second.toLong()))
        return Resp.bulk(String.format(java.util.Locale.ROOT, "%.4f", metres / unit))
    }

    /** Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for. */
    private fun search(client: Client, args: List<String>): ByteArray {
        var centre: Pair<Double, Double>? = null
        var radiusMetres: Double? = null
        var i = 2
        while (i < args.size) {
            when (args[i].uppercase()) {
                "FROMLONLAT" -> {
                    centre = Pair(parseCoordinate(args[i + 1]), parseCoordinate(args[i + 2]))
                    i += 2
                }
                "BYRADIUS" -> {
                    radiusMetres = parseCoordinate(args[i + 1]) * metresPer(args[i + 2])
                    i += 2
                }
                else -> {} // ASC, DESC and friends don't change which members match
            }
            i++
        }
        val from = centre ?: throw CommandError("ERR syntax error")
        val radius = radiusMetres ?: throw CommandError("ERR syntax error")

        val set = db.typed<SortedSet>(args[1]) ?: return Resp.EMPTY_ARRAY
        val found = set.entries().filter { (_, score) -> haversine(from, decode(score.toLong())) <= radius }.keys
        return Resp.bulkArray(found)
    }

    companion object {
        private const val MIN_LATITUDE = -85.05112878
        private const val MAX_LATITUDE = 85.05112878
        private const val MIN_LONGITUDE = -180.0
        private const val MAX_LONGITUDE = 180.0
        private const val LATITUDE_RANGE = MAX_LATITUDE - MIN_LATITUDE
        private const val LONGITUDE_RANGE = MAX_LONGITUDE - MIN_LONGITUDE
        private const val CELLS = 67108864.0 // 2^26: 26 bits for each coordinate

        // The exact radius Redis uses, so our distances agree with theirs to the millimetre.
        private const val EARTH_RADIUS_METRES = 6372797.560856

        fun encode(longitude: Double, latitude: Double): Long {
            val latitudeCell = cell(latitude - MIN_LATITUDE, LATITUDE_RANGE)
            val longitudeCell = cell(longitude - MIN_LONGITUDE, LONGITUDE_RANGE)
            return spreadBits(latitudeCell) or (spreadBits(longitudeCell) shl 1)
        }

        /** Gives back (longitude, latitude): the middle of the cell the score points to. */
        fun decode(score: Long): Pair<Double, Double> {
            val latitudeCell = gatherBits(score)
            val longitudeCell = gatherBits(score ushr 1)
            val latitude = MIN_LATITUDE + LATITUDE_RANGE * (latitudeCell + 0.5) / CELLS
            val longitude = MIN_LONGITUDE + LONGITUDE_RANGE * (longitudeCell + 0.5) / CELLS
            return Pair(longitude, latitude)
        }

        private fun cell(offset: Double, range: Double): Long = minOf((CELLS * offset / range).toLong(), CELLS.toLong() - 1)

        /** Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate. */
        private fun spreadBits(input: Long): Long {
            var value = input and 0xFFFFFFFFL
            value = (value or (value shl 16)) and 0x0000FFFF0000FFFFL
            value = (value or (value shl 8)) and 0x00FF00FF00FF00FFL
            value = (value or (value shl 4)) and 0x0F0F0F0F0F0F0F0FL
            value = (value or (value shl 2)) and 0x3333333333333333L
            value = (value or (value shl 1)) and 0x5555555555555555L
            return value
        }

        /** The reverse of spreadBits: picks out the even bits and packs them together. */
        private fun gatherBits(input: Long): Long {
            var value = input and 0x5555555555555555L
            value = (value or (value ushr 1)) and 0x3333333333333333L
            value = (value or (value ushr 2)) and 0x0F0F0F0F0F0F0F0FL
            value = (value or (value ushr 4)) and 0x00FF00FF00FF00FFL
            value = (value or (value ushr 8)) and 0x0000FFFF0000FFFFL
            value = (value or (value ushr 16)) and 0x00000000FFFFFFFFL
            return value
        }

        /** Great-circle distance between two (longitude, latitude) points, in metres. */
        private fun haversine(from: Pair<Double, Double>, to: Pair<Double, Double>): Double {
            val fromLatitude = Math.toRadians(from.second)
            val toLatitude = Math.toRadians(to.second)
            val u = sin((toLatitude - fromLatitude) / 2)
            val v = sin(Math.toRadians(to.first - from.first) / 2)
            return 2 * EARTH_RADIUS_METRES * asin(sqrt(u * u + cos(fromLatitude) * cos(toLatitude) * v * v))
        }

        private fun metresPer(unit: String): Double = when (unit.lowercase()) {
            "m" -> 1.0
            "km" -> 1000.0
            "mi" -> 1609.34
            "ft" -> 0.3048
            else -> throw CommandError("ERR unsupported unit provided. please use M, KM, FT, MI")
        }

        private fun parseCoordinate(text: String): Double =
            text.toDoubleOrNull() ?: throw CommandError("ERR value is not a valid float")
    }
}
