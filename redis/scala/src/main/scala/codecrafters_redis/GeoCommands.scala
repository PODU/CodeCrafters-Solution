package codecrafters_redis

import java.util.Locale
import scala.collection.mutable

// Stored in a plain sorted set. Scores are 52-bit geohashes (lat/lon bits
// interleaved), so nearby places tend to get nearby scores.
final class GeoCommands(db: Database) {
  import GeoCommands.*

  def register(handlers: mutable.Map[String, Handler]): Unit = {
    handlers("GEOADD") = add
    handlers("GEOPOS") = position
    handlers("GEODIST") = distance
    handlers("GEOSEARCH") = search
  }

  private def add(client: Client, args: Args): Array[Byte] = {
    val key = args(1)
    val triples = args.drop(2)
    if (triples.isEmpty || triples.size % 3 != 0) throw new IndexOutOfBoundsException()

    val located = triples.grouped(3).map { triple =>
      val longitude = parseCoordinate(triple(0))
      val latitude = parseCoordinate(triple(1))
      if (longitude < MinLongitude || longitude > MaxLongitude || latitude < MinLatitude || latitude > MaxLatitude) {
        throw new CommandError(String.format(Locale.ROOT, "ERR invalid longitude,latitude pair %f,%f",
          Double.box(longitude), Double.box(latitude)))
      }
      (triple(2), encode(longitude, latitude))
    }.toVector

    val set = db.typed[SortedSet](key).getOrElse {
      val created = new SortedSet
      db.put(key, created)
      created
    }
    val added = located.count { case (member, score) => set.add(member, score.toDouble) }
    db.touch(key)
    Resp.integer(added.toLong)
  }

  private def position(client: Client, args: Args): Array[Byte] = {
    val set = db.typed[SortedSet](args(1))
    Resp.array(args.drop(2).map { member =>
      set.flatMap(_.score(member)) match {
        case None => Resp.NullArray
        case Some(score) =>
          val (longitude, latitude) = decode(score.toLong)
          Resp.bulkArray(Seq(SortedSetCommands.formatNumber(longitude), SortedSetCommands.formatNumber(latitude)))
      }
    })
  }

  private def distance(client: Client, args: Args): Array[Byte] = {
    val set = db.typed[SortedSet](args(1))
    val unit = if (args.size > 4) metresPer(args(4)) else 1.0
    (set.flatMap(_.score(args(2))), set.flatMap(_.score(args(3)))) match {
      case (Some(first), Some(second)) =>
        val metres = haversine(decode(first.toLong), decode(second.toLong))
        Resp.bulk(String.format(Locale.ROOT, "%.4f", Double.box(metres / unit)))
      case _ => Resp.NullBulk
    }
  }

  // Only FROMLONLAT ... BYRADIUS ..., which is all the challenge uses.
  private def search(client: Client, args: Args): Array[Byte] = {
    var centre: Option[(Double, Double)] = None
    var radiusMetres: Option[Double] = None
    var i = 2
    while (i < args.size) {
      args(i).toUpperCase match {
        case "FROMLONLAT" =>
          centre = Some((parseCoordinate(args(i + 1)), parseCoordinate(args(i + 2))))
          i += 2
        case "BYRADIUS" =>
          radiusMetres = Some(parseCoordinate(args(i + 1)) * metresPer(args(i + 2)))
          i += 2
        case _ => () // ASC, DESC and friends don't change which members match
      }
      i += 1
    }
    (centre, radiusMetres) match {
      case (Some(from), Some(radius)) =>
        val found = db.typed[SortedSet](args(1)).toSeq.flatMap { set =>
          set.entries.collect { case (member, score) if haversine(from, decode(score.toLong)) <= radius => member }
        }
        Resp.bulkArray(found)
      case _ => throw new CommandError("ERR syntax error")
    }
  }
}

object GeoCommands {
  private val MinLatitude = -85.05112878
  private val MaxLatitude = 85.05112878
  private val MinLongitude = -180.0
  private val MaxLongitude = 180.0
  private val LatitudeRange = MaxLatitude - MinLatitude
  private val LongitudeRange = MaxLongitude - MinLongitude
  private val Cells = (1 << 26).toDouble // 26 bits for each coordinate

  // The exact radius Redis uses, so our distances agree with theirs to the millimetre.
  private val EarthRadiusMetres = 6372797.560856

  def encode(longitude: Double, latitude: Double): Long = {
    val latitudeCell = cell(latitude - MinLatitude, LatitudeRange)
    val longitudeCell = cell(longitude - MinLongitude, LongitudeRange)
    spreadBits(latitudeCell) | (spreadBits(longitudeCell) << 1)
  }

  // (longitude, latitude) of the cell's centre.
  def decode(score: Long): (Double, Double) = {
    val latitudeCell = gatherBits(score)
    val longitudeCell = gatherBits(score >>> 1)
    val latitude = MinLatitude + LatitudeRange * (latitudeCell + 0.5) / Cells
    val longitude = MinLongitude + LongitudeRange * (longitudeCell + 0.5) / Cells
    (longitude, latitude)
  }

  private def cell(offset: Double, range: Double): Long = math.min((Cells * offset / range).toLong, Cells.toLong - 1)

  // bit n -> bit 2n, leaving gaps for the other coordinate.
  private def spreadBits(input: Long): Long = {
    var value = input & 0xFFFFFFFFL
    value = (value | (value << 16)) & 0x0000FFFF0000FFFFL
    value = (value | (value << 8)) & 0x00FF00FF00FF00FFL
    value = (value | (value << 4)) & 0x0F0F0F0F0F0F0F0FL
    value = (value | (value << 2)) & 0x3333333333333333L
    value = (value | (value << 1)) & 0x5555555555555555L
    value
  }

  // Inverse of spreadBits.
  private def gatherBits(input: Long): Long = {
    var value = input & 0x5555555555555555L
    value = (value | (value >>> 1)) & 0x3333333333333333L
    value = (value | (value >>> 2)) & 0x0F0F0F0F0F0F0F0FL
    value = (value | (value >>> 4)) & 0x00FF00FF00FF00FFL
    value = (value | (value >>> 8)) & 0x0000FFFF0000FFFFL
    value = (value | (value >>> 16)) & 0x00000000FFFFFFFFL
    value
  }

  // Metres between two (longitude, latitude) points.
  private def haversine(from: (Double, Double), to: (Double, Double)): Double = {
    val fromLatitude = math.toRadians(from._2)
    val toLatitude = math.toRadians(to._2)
    val u = math.sin((toLatitude - fromLatitude) / 2)
    val v = math.sin(math.toRadians(to._1 - from._1) / 2)
    2 * EarthRadiusMetres * math.asin(math.sqrt(u * u + math.cos(fromLatitude) * math.cos(toLatitude) * v * v))
  }

  private def metresPer(unit: String): Double = unit.toLowerCase(Locale.ROOT) match {
    case "m" => 1.0
    case "km" => 1000.0
    case "mi" => 1609.34
    case "ft" => 0.3048
    case _ => throw new CommandError("ERR unsupported unit provided. please use M, KM, FT, MI")
  }

  private def parseCoordinate(text: String): Double =
    text.toDoubleOption.getOrElse(throw new CommandError("ERR value is not a valid float"))
}
