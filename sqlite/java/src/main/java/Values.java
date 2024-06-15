import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

/** Comparing and printing column values (null, Long, Double, String or byte[]). */
final class Values {
    private Values() { }

    /**
     * SQLite's sort order: NULL, then numbers, then text, then blobs. Text
     * compares byte by byte as UTF-8, which is the default BINARY collation.
     */
    static int compare(Object a, Object b) {
        int classA = sortClass(a);
        int classB = sortClass(b);
        if (classA != classB) {
            return Integer.compare(classA, classB);
        }
        return switch (a) {
            case null -> 0;
            case Long x when b instanceof Long y -> Long.compare(x, y);
            case Number x -> Double.compare(x.doubleValue(), ((Number) b).doubleValue());
            case String x -> Arrays.compareUnsigned(
                    x.getBytes(StandardCharsets.UTF_8), ((String) b).getBytes(StandardCharsets.UTF_8));
            case byte[] x -> Arrays.compareUnsigned(x, (byte[]) b);
            default -> throw new IllegalArgumentException("can't compare " + a);
        };
    }

    private static int sortClass(Object value) {
        return switch (value) {
            case null -> 0;
            case Number n -> 1;
            case String s -> 2;
            default -> 3;
        };
    }

    /**
     * Comparison for WHERE. Like SQLite comparing a text column with a number,
     * text that looks like a number is compared as one.
     */
    static int compareLoosely(Object a, Object b) {
        if (a instanceof Number && b instanceof String text) {
            Object number = asNumber(text);
            return compare(a, number == null ? b : number);
        }
        if (a instanceof String text && b instanceof Number) {
            Object number = asNumber(text);
            return compare(number == null ? a : number, b);
        }
        return compare(a, b);
    }

    private static Object asNumber(String text) {
        try {
            return Long.parseLong(text.strip());
        } catch (NumberFormatException notAnInteger) {
            try {
                return Double.parseDouble(text.strip());
            } catch (NumberFormatException notANumber) {
                return null;
            }
        }
    }

    /** Formats a value the way the sqlite3 shell prints it: NULL as nothing at all. */
    static String format(Object value) {
        return switch (value) {
            case null -> "";
            case Double d -> formatReal(d);
            case byte[] blob -> new String(blob, StandardCharsets.UTF_8);
            default -> value.toString();
        };
    }

    private static String formatReal(double d) {
        if (Double.isInfinite(d)) {
            return d > 0 ? "Inf" : "-Inf";
        }
        // Whole numbers keep a ".0", as in SQLite. Otherwise, print the fewest
        // digits that still give back the same double.
        if (d == Math.rint(d) && Math.abs(d) < 1e15) {
            return (long) d + ".0";
        }
        return BigDecimal.valueOf(d).toString();
    }
}
