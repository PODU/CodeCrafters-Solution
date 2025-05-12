package codecrafters_redis

import java.math.BigDecimal
import scala.collection.mutable

// Ordered by score, ties broken by name.
final class SortedSet {
  // Same members twice: one for score lookup, one for ordering.
  private val scores = mutable.HashMap.empty[String, Double]
  private val ordered = mutable.TreeSet.empty[(Double, String)](using SortedSet.ByScoreThenName)

  // true if the member is new
  def add(name: String, score: Double): Boolean = {
    val previous = scores.put(name, score)
    previous.foreach(old => ordered.remove((old, name)))
    ordered.add((score, name))
    previous.isEmpty
  }

  def remove(name: String): Boolean = scores.remove(name) match {
    case Some(score) =>
      ordered.remove((score, name))
      true
    case None => false
  }

  def score(name: String): Option[Double] = scores.get(name)

  def rank(name: String): Option[Int] = scores.get(name).map(score => ordered.rangeUntil((score, name)).size)

  def size: Int = scores.size

  // Inclusive on both ends.
  def range(start: Int, stop: Int): Seq[String] = ordered.iterator.slice(start, stop + 1).map(_._2).toVector

  def entries: collection.Map[String, Double] = scores
}

object SortedSet {
  object ByScoreThenName extends Ordering[(Double, String)] {
    def compare(a: (Double, String), b: (Double, String)): Int = {
      val byScore = java.lang.Double.compare(a._1, b._1)
      if (byScore != 0) byScore else a._2.compareTo(b._2)
    }
  }
}

final class SortedSetCommands(db: Database) {
  def register(handlers: mutable.Map[String, Handler]): Unit = {
    handlers("ZADD") = add
    handlers("ZRANK") = (_, args) =>
      db.typed[SortedSet](args(1)).flatMap(_.rank(args(2))).fold(Resp.NullBulk)(rank => Resp.integer(rank.toLong))
    handlers("ZRANGE") = range
    handlers("ZCARD") = (_, args) => Resp.integer(db.typed[SortedSet](args(1)).fold(0)(_.size).toLong)
    handlers("ZSCORE") = (_, args) =>
      Resp.bulk(db.typed[SortedSet](args(1)).flatMap(_.score(args(2))).map(SortedSetCommands.formatNumber))
    handlers("ZREM") = remove
  }

  private def add(client: Client, args: Args): Array[Byte] = {
    val key = args(1)
    val pairs = args.drop(2)
    if (pairs.isEmpty || pairs.size % 2 != 0) throw new IndexOutOfBoundsException()

    // Parse every score first so a bad one leaves the set untouched.
    val scores = pairs.grouped(2).map(pair => (SortedSetCommands.parseScore(pair(0)), pair(1))).toVector
    val set = db.typed[SortedSet](key).getOrElse {
      val created = new SortedSet
      db.put(key, created)
      created
    }
    val added = scores.count { case (score, member) => set.add(member, score) }
    db.touch(key)
    Resp.integer(added.toLong)
  }

  private def range(client: Client, args: Args): Array[Byte] = db.typed[SortedSet](args(1)) match {
    case None => Resp.EmptyArray
    case Some(set) =>
      ListCommands.resolveRange(args(2).toLong, args(3).toLong, set.size) match {
        case None => Resp.EmptyArray
        case Some((start, stop)) => Resp.bulkArray(set.range(start, stop))
      }
  }

  private def remove(client: Client, args: Args): Array[Byte] = {
    val key = args(1)
    db.typed[SortedSet](key) match {
      case None => Resp.integer(0)
      case Some(set) =>
        val removed = args.drop(2).count(set.remove)
        if (set.size == 0) db.remove(key) else if (removed > 0) db.touch(key)
        Resp.integer(removed.toLong)
    }
  }
}

object SortedSetCommands {
  def parseScore(text: String): Double = text.toLowerCase match {
    case "inf" | "+inf" => Double.PositiveInfinity
    case "-inf" => Double.NegativeInfinity
    case _ =>
      text.toDoubleOption.filterNot(_.isNaN).getOrElse(throw new CommandError("ERR value is not a valid float"))
  }

  // Redis style: no exponent, no trailing ".0", shortest round-trip digits.
  // Geo scores like 3663832614298053 must not come out as 3.663832614298053E15.
  def formatNumber(value: Double): String =
    if (value.isInfinite) { if (value > 0) "inf" else "-inf" }
    else if (value == math.rint(value) && math.abs(value) < 1e17) value.toLong.toString
    else new BigDecimal(java.lang.Double.toString(value)).stripTrailingZeros().toPlainString
}
