import java.math.BigDecimal
import java.math.RoundingMode

/**
 * Lox has a single number type, a double, but prints it three different ways
 * depending on where it shows up.
 */
object Numbers {
    /** For tokens and syntax trees: rounded to six decimals, trailing zeros trimmed, always a decimal point. 42 is 42.0. */
    fun literal(value: Double): String {
        val fixed = BigDecimal(value).setScale(6, RoundingMode.HALF_EVEN).toPlainString()
        val trimmed = fixed.trimEnd('0')
        return if (trimmed.endsWith(".")) trimmed + "0" else trimmed
    }

    /** For print: the shortest digits that read back as the same double, never in exponent form. 42 is 42. */
    fun plain(value: Double): String {
        if (value.isNaN() || value.isInfinite()) return special(value)
        if (value == 0.0) return if (1 / value < 0) "-0" else "0"
        return BigDecimal(value.toString()).stripTrailingZeros().toPlainString()
    }

    /**
     * For the result of the evaluate command (Go's %v): the same shortest digits,
     * but in exponent form from a million up and below 0.0001, as in 1e+06 or 1e-05.
     */
    fun compact(value: Double): String {
        if (value.isNaN() || value.isInfinite() || value == 0.0) return plain(value)
        val exact = BigDecimal(value.toString()).stripTrailingZeros()
        val exponent = exact.precision() - exact.scale() - 1
        if (exponent >= -4 && exponent < 6) return plain(value)

        val digits = exact.unscaledValue().abs().toString()
        val mantissa = if (digits.length == 1) digits else digits.substring(0, 1) + "." + digits.substring(1)
        val sign = if (exponent < 0) "-" else "+"
        val power = Math.abs(exponent).toString().padStart(2, '0')
        return (if (value < 0) "-" else "") + mantissa + "e" + sign + power
    }

    /** What tokenize prints in the literal column: strings bare, numbers as literal(), and null when there's nothing. */
    fun describeLiteral(literal: Any?): String = when (literal) {
        is Double -> literal(literal)
        null -> "null"
        else -> literal.toString()
    }

    private fun special(value: Double): String = when {
        value.isNaN() -> "NaN"
        value > 0 -> "+Inf"
        else -> "-Inf"
    }
}
