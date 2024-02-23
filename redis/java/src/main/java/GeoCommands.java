import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * Locations live in an ordinary sorted set. Each score is a 52-bit geohash made
 * by interleaving the bits of the latitude and longitude, so places that are
 * close together tend to get scores that are close together.
 */
final class GeoCommands {
    private static final double MIN_LATITUDE = -85.05112878;
    private static final double MAX_LATITUDE = 85.05112878;
    private static final double MIN_LONGITUDE = -180;
    private static final double MAX_LONGITUDE = 180;
    private static final double LATITUDE_RANGE = MAX_LATITUDE - MIN_LATITUDE;
    private static final double LONGITUDE_RANGE = MAX_LONGITUDE - MIN_LONGITUDE;
    private static final double CELLS = 1 << 26; // 26 bits for each coordinate

    // The exact radius Redis uses, so our distances agree with theirs to the millimetre.
    private static final double EARTH_RADIUS_METRES = 6372797.560856;

    private final Database db;

    GeoCommands(Database db) {
        this.db = db;
    }

    void register(Map<String, Commands.Handler> handlers) {
        handlers.put("GEOADD", this::add);
        handlers.put("GEOPOS", this::position);
        handlers.put("GEODIST", this::distance);
        handlers.put("GEOSEARCH", this::search);
    }

    private byte[] add(Client client, List<String> args) {
        String key = args.get(1);
        List<String> triples = args.subList(2, args.size());
        if (triples.isEmpty() || triples.size() % 3 != 0) {
            throw new IndexOutOfBoundsException();
        }

        long[] scores = new long[triples.size() / 3];
        for (int i = 0; i < scores.length; i++) {
            double longitude = parseCoordinate(triples.get(i * 3));
            double latitude = parseCoordinate(triples.get(i * 3 + 1));
            if (longitude < MIN_LONGITUDE || longitude > MAX_LONGITUDE
                    || latitude < MIN_LATITUDE || latitude > MAX_LATITUDE) {
                throw new CommandError(String.format(Locale.ROOT,
                        "ERR invalid longitude,latitude pair %f,%f", longitude, latitude));
            }
            scores[i] = encode(longitude, latitude);
        }

        SortedSet set = db.get(key, SortedSet.class);
        if (set == null) {
            set = new SortedSet();
            db.put(key, set);
        }
        int added = 0;
        for (int i = 0; i < scores.length; i++) {
            if (set.add(triples.get(i * 3 + 2), scores[i])) {
                added++;
            }
        }
        db.touch(key);
        return Resp.integer(added);
    }

    private byte[] position(Client client, List<String> args) {
        SortedSet set = db.get(args.get(1), SortedSet.class);
        List<byte[]> positions = new ArrayList<>();
        for (String member : args.subList(2, args.size())) {
            Double score = set == null ? null : set.score(member);
            if (score == null) {
                positions.add(Resp.NULL_ARRAY);
            } else {
                double[] point = decode(score.longValue());
                positions.add(Resp.bulkArray(List.of(
                        SortedSetCommands.formatNumber(point[0]), SortedSetCommands.formatNumber(point[1]))));
            }
        }
        return Resp.array(positions);
    }

    private byte[] distance(Client client, List<String> args) {
        SortedSet set = db.get(args.get(1), SortedSet.class);
        double unit = args.size() > 4 ? metresPer(args.get(4)) : 1;
        Double first = set == null ? null : set.score(args.get(2));
        Double second = set == null ? null : set.score(args.get(3));
        if (first == null || second == null) {
            return Resp.NULL_BULK;
        }
        double metres = haversine(decode(first.longValue()), decode(second.longValue()));
        return Resp.bulk(String.format(Locale.ROOT, "%.4f", metres / unit));
    }

    /** Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for. */
    private byte[] search(Client client, List<String> args) {
        double[] centre = null;
        Double radiusMetres = null;
        for (int i = 2; i < args.size(); i++) {
            switch (args.get(i).toUpperCase(Locale.ROOT)) {
                case "FROMLONLAT" -> {
                    centre = new double[] {parseCoordinate(args.get(i + 1)), parseCoordinate(args.get(i + 2))};
                    i += 2;
                }
                case "BYRADIUS" -> {
                    radiusMetres = parseCoordinate(args.get(i + 1)) * metresPer(args.get(i + 2));
                    i += 2;
                }
                default -> { } // ASC, DESC and friends don't change which members match
            }
        }
        if (centre == null || radiusMetres == null) {
            throw new CommandError("ERR syntax error");
        }

        SortedSet set = db.get(args.get(1), SortedSet.class);
        List<String> found = new ArrayList<>();
        if (set != null) {
            for (Map.Entry<String, Double> member : set.scores().entrySet()) {
                if (haversine(centre, decode(member.getValue().longValue())) <= radiusMetres) {
                    found.add(member.getKey());
                }
            }
        }
        return Resp.bulkArray(found);
    }

    static long encode(double longitude, double latitude) {
        long latitudeCell = cell(latitude - MIN_LATITUDE, LATITUDE_RANGE);
        long longitudeCell = cell(longitude - MIN_LONGITUDE, LONGITUDE_RANGE);
        return spreadBits(latitudeCell) | (spreadBits(longitudeCell) << 1);
    }

    /** Gives back {longitude, latitude}: the middle of the cell the score points to. */
    static double[] decode(long score) {
        long latitudeCell = gatherBits(score);
        long longitudeCell = gatherBits(score >>> 1);
        double latitude = MIN_LATITUDE + LATITUDE_RANGE * (latitudeCell + 0.5) / CELLS;
        double longitude = MIN_LONGITUDE + LONGITUDE_RANGE * (longitudeCell + 0.5) / CELLS;
        return new double[] {longitude, latitude};
    }

    private static long cell(double offset, double range) {
        return Math.min((long) (CELLS * offset / range), (long) CELLS - 1);
    }

    /** Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate. */
    private static long spreadBits(long value) {
        value &= 0xFFFFFFFFL;
        value = (value | (value << 16)) & 0x0000FFFF0000FFFFL;
        value = (value | (value << 8)) & 0x00FF00FF00FF00FFL;
        value = (value | (value << 4)) & 0x0F0F0F0F0F0F0F0FL;
        value = (value | (value << 2)) & 0x3333333333333333L;
        value = (value | (value << 1)) & 0x5555555555555555L;
        return value;
    }

    /** The reverse of spreadBits: picks out the even bits and packs them together. */
    private static long gatherBits(long value) {
        value &= 0x5555555555555555L;
        value = (value | (value >>> 1)) & 0x3333333333333333L;
        value = (value | (value >>> 2)) & 0x0F0F0F0F0F0F0F0FL;
        value = (value | (value >>> 4)) & 0x00FF00FF00FF00FFL;
        value = (value | (value >>> 8)) & 0x0000FFFF0000FFFFL;
        value = (value | (value >>> 16)) & 0x00000000FFFFFFFFL;
        return value;
    }

    /** Great-circle distance between two {longitude, latitude} points, in metres. */
    private static double haversine(double[] from, double[] to) {
        double fromLatitude = Math.toRadians(from[1]);
        double toLatitude = Math.toRadians(to[1]);
        double u = Math.sin((toLatitude - fromLatitude) / 2);
        double v = Math.sin(Math.toRadians(to[0] - from[0]) / 2);
        return 2 * EARTH_RADIUS_METRES * Math.asin(Math.sqrt(u * u + Math.cos(fromLatitude) * Math.cos(toLatitude) * v * v));
    }

    private static double metresPer(String unit) {
        return switch (unit.toLowerCase(Locale.ROOT)) {
            case "m" -> 1;
            case "km" -> 1000;
            case "mi" -> 1609.34;
            case "ft" -> 0.3048;
            default -> throw new CommandError("ERR unsupported unit provided. please use M, KM, FT, MI");
        };
    }

    private static double parseCoordinate(String text) {
        try {
            return Double.parseDouble(text);
        } catch (NumberFormatException e) {
            throw new CommandError("ERR value is not a valid float");
        }
    }
}
