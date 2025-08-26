package codecrafters_interpreter

import java.math.{BigDecimal as JBigDecimal, RoundingMode}

// One number type, three ways to print it depending on context. Each matches
// what the reference implementation (and so the tests) produces.
object Numbers:
  // Tokens and ASTs: six decimals, trailing zeros trimmed, always a point. 42 -> 42.0
  def literal(value: Double): String =
    val fixed = new JBigDecimal(value).setScale(6, RoundingMode.HALF_EVEN).toPlainString
    val trimmed = fixed.replaceAll("0+$", "")
    if trimmed.endsWith(".") then trimmed + "0" else trimmed

  // print: shortest round-tripping digits, never in exponent form. 42 -> 42
  def plain(value: Double): String =
    if java.lang.Double.isNaN(value) || java.lang.Double.isInfinite(value) then special(value)
    else if value == 0 then (if 1 / value < 0 then "-0" else "0")
    else new JBigDecimal(java.lang.Double.toString(value)).stripTrailingZeros().toPlainString

  // evaluate: the reference uses Go's %v for floats, so exponent form at >= 1e6
  // and below 1e-4 (1e+06, 1e-05).
  def compact(value: Double): String =
    if java.lang.Double.isNaN(value) || java.lang.Double.isInfinite(value) || value == 0 then plain(value)
    else
      val exact = new JBigDecimal(java.lang.Double.toString(value)).stripTrailingZeros()
      val exponent = exact.precision() - exact.scale() - 1
      if exponent >= -4 && exponent < 6 then plain(value)
      else
        val digits = exact.unscaledValue().abs().toString
        val mantissa = if digits.length == 1 then digits else s"${digits.charAt(0)}.${digits.substring(1)}"
        val sign = if exponent < 0 then "-" else "+"
        val power = "%02d".format(math.abs(exponent))
        (if value < 0 then "-" else "") + mantissa + "e" + sign + power

  // tokenize's literal column.
  def describeLiteral(value: Any): String = value match
    case number: Double => literal(number)
    case null => "null"
    case other => other.toString

  private def special(value: Double): String =
    if java.lang.Double.isNaN(value) then "NaN"
    else if value > 0 then "+Inf"
    else "-Inf"
