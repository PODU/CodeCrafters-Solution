import java.math.BigDecimal;
import java.util.List;
import java.util.Map;

final class SortedSetCommands {
    private final Database db;

    SortedSetCommands(Database db) {
        this.db = db;
    }

    void register(Map<String, Commands.Handler> handlers) {
        handlers.put("ZADD", this::add);
        handlers.put("ZRANK", (client, args) -> {
            SortedSet set = db.get(args.get(1), SortedSet.class);
            Integer rank = set == null ? null : set.rank(args.get(2));
            return rank == null ? Resp.NULL_BULK : Resp.integer(rank);
        });
        handlers.put("ZRANGE", this::range);
        handlers.put("ZCARD", (client, args) -> {
            SortedSet set = db.get(args.get(1), SortedSet.class);
            return Resp.integer(set == null ? 0 : set.size());
        });
        handlers.put("ZSCORE", (client, args) -> {
            SortedSet set = db.get(args.get(1), SortedSet.class);
            Double score = set == null ? null : set.score(args.get(2));
            return Resp.bulk(score == null ? null : formatNumber(score));
        });
        handlers.put("ZREM", this::remove);
    }

    private byte[] add(Client client, List<String> args) {
        String key = args.get(1);
        List<String> pairs = args.subList(2, args.size());
        if (pairs.isEmpty() || pairs.size() % 2 != 0) {
            throw new IndexOutOfBoundsException();
        }

        // Parse every score first so a bad one leaves the set untouched.
        double[] scores = new double[pairs.size() / 2];
        for (int i = 0; i < scores.length; i++) {
            scores[i] = parseScore(pairs.get(i * 2));
        }

        SortedSet set = db.get(key, SortedSet.class);
        if (set == null) {
            set = new SortedSet();
            db.put(key, set);
        }
        int added = 0;
        for (int i = 0; i < scores.length; i++) {
            if (set.add(pairs.get(i * 2 + 1), scores[i])) {
                added++;
            }
        }
        db.touch(key);
        return Resp.integer(added);
    }

    private byte[] range(Client client, List<String> args) {
        SortedSet set = db.get(args.get(1), SortedSet.class);
        if (set == null) {
            return Resp.EMPTY_ARRAY;
        }
        int[] bounds = ListCommands.resolveRange(Long.parseLong(args.get(2)), Long.parseLong(args.get(3)), set.size());
        return bounds == null ? Resp.EMPTY_ARRAY : Resp.bulkArray(set.range(bounds[0], bounds[1]));
    }

    private byte[] remove(Client client, List<String> args) {
        String key = args.get(1);
        SortedSet set = db.get(key, SortedSet.class);
        if (set == null) {
            return Resp.integer(0);
        }
        long removed = args.subList(2, args.size()).stream().filter(set::remove).count();
        if (set.size() == 0) {
            db.remove(key);
        } else if (removed > 0) {
            db.touch(key);
        }
        return Resp.integer(removed);
    }

    private static double parseScore(String text) {
        switch (text.toLowerCase()) {
            case "inf", "+inf" -> {
                return Double.POSITIVE_INFINITY;
            }
            case "-inf" -> {
                return Double.NEGATIVE_INFINITY;
            }
            default -> {
                try {
                    double score = Double.parseDouble(text);
                    if (!Double.isNaN(score)) {
                        return score;
                    }
                } catch (NumberFormatException e) {
                    // falls through to the error below
                }
                throw new CommandError("ERR value is not a valid float");
            }
        }
    }

    /**
     * Prints a double the way Redis does: no exponent, no trailing ".0", and just
     * enough digits to read back the same number. Geo scores like 3663832614298053
     * have to come out whole, not as 3.663832614298053E15.
     */
    static String formatNumber(double value) {
        if (Double.isInfinite(value)) {
            return value > 0 ? "inf" : "-inf";
        }
        if (value == Math.rint(value) && Math.abs(value) < 1e17) {
            return Long.toString((long) value);
        }
        return new BigDecimal(Double.toString(value)).stripTrailingZeros().toPlainString();
    }
}
