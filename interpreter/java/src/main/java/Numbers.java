import java.math.BigDecimal;
import java.math.RoundingMode;

/**
 * Lox has a single number type, a double, but prints it three different ways
 * depending on where it shows up. These match the reference implementation
 * the tests compare against.
 */
final class Numbers {
    private Numbers() { }

    /** For tokens and syntax trees: rounded to six decimals, trailing zeros trimmed, always a decimal point. 42 is 42.0. */
    static String literal(double value) {
        String fixed = new BigDecimal(value).setScale(6, RoundingMode.HALF_EVEN).toPlainString();
        String trimmed = fixed.replaceAll("0+$", "");
        return trimmed.endsWith(".") ? trimmed + "0" : trimmed;
    }

    /** For print: the shortest digits that read back as the same double, never in exponent form. 42 is 42. */
    static String plain(double value) {
        if (Double.isNaN(value) || Double.isInfinite(value)) {
            return special(value);
        }
        if (value == 0) {
            return 1 / value < 0 ? "-0" : "0";
        }
        return new BigDecimal(Double.toString(value)).stripTrailingZeros().toPlainString();
    }

    /**
     * For the result of the evaluate command, which the reference prints with
     * Go's default float format: the same shortest digits, but in exponent form
     * from a million up and below 0.0001, as in 1e+06 or 1e-05.
     */
    static String compact(double value) {
        if (Double.isNaN(value) || Double.isInfinite(value) || value == 0) {
            return plain(value);
        }
        BigDecimal exact = new BigDecimal(Double.toString(value)).stripTrailingZeros();
        int exponent = exact.precision() - exact.scale() - 1;
        if (exponent >= -4 && exponent < 6) {
            return plain(value);
        }

        String digits = exact.unscaledValue().abs().toString();
        String mantissa = digits.length() == 1 ? digits : digits.charAt(0) + "." + digits.substring(1);
        String sign = exponent < 0 ? "-" : "+";
        String power = String.format("%02d", Math.abs(exponent));
        return (value < 0 ? "-" : "") + mantissa + "e" + sign + power;
    }

    /** What tokenize prints in the literal column: strings bare, numbers as literal(), and null when there's nothing. */
    static String describeLiteral(Object literal) {
        if (literal instanceof Double number) {
            return literal(number);
        }
        return literal == null ? "null" : literal.toString();
    }

    private static String special(double value) {
        if (Double.isNaN(value)) {
            return "NaN";
        }
        return value > 0 ? "+Inf" : "-Inf";
    }
}
