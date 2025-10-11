package codecrafters_sqlite

import java.nio.charset.StandardCharsets.UTF_8
import java.util.Arrays

type Value = Long | Double | String | Array[Byte] | Null

object Values:
  // SQLite's order: NULL < numbers < text < blobs. Text compares as UTF-8
  // bytes (the default BINARY collation).
  def compare(a: Value, b: Value): Int =
    val classA = sortClass(a)
    val classB = sortClass(b)
    if classA != classB then Integer.compare(classA, classB)
    else
      (a, b) match
        case (null, _)                      => 0
        case (x: Long, y: Long)             => java.lang.Long.compare(x, y)
        case (x: String, y: String)         => Arrays.compareUnsigned(x.getBytes(UTF_8), y.getBytes(UTF_8))
        case (x: Array[Byte], y: Array[Byte]) => Arrays.compareUnsigned(x, y)
        case _                              => java.lang.Double.compare(toDouble(a), toDouble(b))

  private def sortClass(value: Value): Int = value match
    case null                => 0
    case _: Long | _: Double => 1
    case _: String           => 2
    case _                   => 3

  private def isNumber(value: Value): Boolean = sortClass(value) == 1

  private def toDouble(value: Value): Double = value match
    case x: Long   => x.toDouble
    case x: Double => x
    case _         => throw new IllegalArgumentException(s"can't compare $value")

  // For WHERE: as in SQLite, numeric-looking text compared with a number is compared as a number.
  def compareLoosely(a: Value, b: Value): Int = (a, b) match
    case (_, text: String) if isNumber(a) => compare(a, asNumber(text).getOrElse(text))
    case (text: String, _) if isNumber(b) => compare(asNumber(text).getOrElse(text), b)
    case _                                => compare(a, b)

  private def asNumber(text: String): Option[Long | Double] =
    val stripped = text.strip()
    try Some(java.lang.Long.parseLong(stripped))
    catch
      case _: NumberFormatException =>
        try Some(java.lang.Double.parseDouble(stripped))
        catch case _: NumberFormatException => None

  // As the sqlite3 shell prints it; NULL is empty.
  def format(value: Value): String = value match
    case null              => ""
    case d: Double         => formatReal(d)
    case blob: Array[Byte] => new String(blob, UTF_8)
    case other             => other.toString

  private def formatReal(d: Double): String =
    if d.isInfinite then (if d > 0 then "Inf" else "-Inf")
    // Whole numbers keep a ".0", as in SQLite. Otherwise, print the fewest
    // digits that still give back the same double.
    else if d == math.rint(d) && math.abs(d) < 1e15 then s"${d.toLong}.0"
    else java.math.BigDecimal.valueOf(d).toString
