using System.Globalization;

namespace CodecraftersRedis;

/// <summary>
/// Locations live in an ordinary sorted set. Each score is a 52-bit geohash made
/// by interleaving the bits of the latitude and longitude, so places that are
/// close together tend to get scores that are close together.
/// </summary>
public sealed class GeoCommands
{
    private const double MinLatitude = -85.05112878;
    private const double MaxLatitude = 85.05112878;
    private const double MinLongitude = -180;
    private const double MaxLongitude = 180;
    private const double LatitudeRange = MaxLatitude - MinLatitude;
    private const double LongitudeRange = MaxLongitude - MinLongitude;
    private const double Cells = 1 << 26; // 26 bits for each coordinate

    // The exact radius Redis uses, so our distances agree with theirs to the millimetre.
    private const double EarthRadiusMetres = 6372797.560856;

    private readonly Database _db;

    public GeoCommands(Database db)
    {
        _db = db;
    }

    public void Register(Dictionary<string, Handler> handlers)
    {
        handlers["GEOADD"] = Add;
        handlers["GEOPOS"] = Position;
        handlers["GEODIST"] = Distance;
        handlers["GEOSEARCH"] = Search;
    }

    private byte[] Add(Client client, List<string> args)
    {
        string key = args[1];
        var triples = args.Skip(2).ToList();
        if (triples.Count == 0 || triples.Count % 3 != 0)
        {
            throw new WrongArity();
        }

        var scores = new long[triples.Count / 3];
        for (int i = 0; i < scores.Length; i++)
        {
            double longitude = ParseCoordinate(triples[i * 3]);
            double latitude = ParseCoordinate(triples[i * 3 + 1]);
            if (longitude < MinLongitude || longitude > MaxLongitude || latitude < MinLatitude || latitude > MaxLatitude)
            {
                throw new CommandError(string.Format(CultureInfo.InvariantCulture,
                    "ERR invalid longitude,latitude pair {0:F6},{1:F6}", longitude, latitude));
            }
            scores[i] = Encode(longitude, latitude);
        }

        var set = _db.Get<SortedSet>(key);
        if (set == null)
        {
            set = new SortedSet();
            _db.Put(key, set);
        }
        int added = 0;
        for (int i = 0; i < scores.Length; i++)
        {
            if (set.Add(triples[i * 3 + 2], scores[i]))
            {
                added++;
            }
        }
        _db.Touch(key);
        return Resp.Integer(added);
    }

    private byte[] Position(Client client, List<string> args)
    {
        var set = _db.Get<SortedSet>(args[1]);
        var positions = new List<byte[]>();
        foreach (string member in args.Skip(2))
        {
            double? score = set?.Score(member);
            if (score == null)
            {
                positions.Add(Resp.NullArray);
            }
            else
            {
                var (longitude, latitude) = Decode((long)score.Value);
                positions.Add(Resp.BulkArray(new[]
                {
                    SortedSetCommands.FormatNumber(longitude), SortedSetCommands.FormatNumber(latitude),
                }));
            }
        }
        return Resp.Array(positions);
    }

    private byte[] Distance(Client client, List<string> args)
    {
        var set = _db.Get<SortedSet>(args[1]);
        double unit = args.Count > 4 ? MetresPer(args[4]) : 1;
        double? first = set?.Score(args[2]);
        double? second = set?.Score(args[3]);
        if (first == null || second == null)
        {
            return Resp.NullBulk;
        }
        double metres = Haversine(Decode((long)first.Value), Decode((long)second.Value));
        return Resp.Bulk((metres / unit).ToString("F4", CultureInfo.InvariantCulture));
    }

    /// <summary>Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for.</summary>
    private byte[] Search(Client client, List<string> args)
    {
        (double, double)? centre = null;
        double? radiusMetres = null;
        for (int i = 2; i < args.Count; i++)
        {
            switch (args[i].ToUpperInvariant())
            {
                case "FROMLONLAT":
                    centre = (ParseCoordinate(args[i + 1]), ParseCoordinate(args[i + 2]));
                    i += 2;
                    break;
                case "BYRADIUS":
                    radiusMetres = ParseCoordinate(args[i + 1]) * MetresPer(args[i + 2]);
                    i += 2;
                    break;
                default:
                    break; // ASC, DESC and friends don't change which members match
            }
        }
        if (centre == null || radiusMetres == null)
        {
            throw new CommandError("ERR syntax error");
        }

        var set = _db.Get<SortedSet>(args[1]);
        var found = new List<string>();
        if (set != null)
        {
            foreach (var (member, score) in set.Scores)
            {
                if (Haversine(centre.Value, Decode((long)score)) <= radiusMetres.Value)
                {
                    found.Add(member);
                }
            }
        }
        return Resp.BulkArray(found);
    }

    public static long Encode(double longitude, double latitude)
    {
        long latitudeCell = Cell(latitude - MinLatitude, LatitudeRange);
        long longitudeCell = Cell(longitude - MinLongitude, LongitudeRange);
        return SpreadBits(latitudeCell) | (SpreadBits(longitudeCell) << 1);
    }

    /// <summary>Gives back (longitude, latitude): the middle of the cell the score points to.</summary>
    public static (double Longitude, double Latitude) Decode(long score)
    {
        long latitudeCell = GatherBits(score);
        long longitudeCell = GatherBits((long)((ulong)score >> 1));
        double latitude = MinLatitude + LatitudeRange * (latitudeCell + 0.5) / Cells;
        double longitude = MinLongitude + LongitudeRange * (longitudeCell + 0.5) / Cells;
        return (longitude, latitude);
    }

    private static long Cell(double offset, double range) => Math.Min((long)(Cells * offset / range), (long)Cells - 1);

    /// <summary>Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate.</summary>
    private static long SpreadBits(long input)
    {
        ulong value = (ulong)input & 0xFFFFFFFFUL;
        value = (value | (value << 16)) & 0x0000FFFF0000FFFFUL;
        value = (value | (value << 8)) & 0x00FF00FF00FF00FFUL;
        value = (value | (value << 4)) & 0x0F0F0F0F0F0F0F0FUL;
        value = (value | (value << 2)) & 0x3333333333333333UL;
        value = (value | (value << 1)) & 0x5555555555555555UL;
        return (long)value;
    }

    /// <summary>The reverse of SpreadBits: picks out the even bits and packs them together.</summary>
    private static long GatherBits(long input)
    {
        ulong value = (ulong)input & 0x5555555555555555UL;
        value = (value | (value >> 1)) & 0x3333333333333333UL;
        value = (value | (value >> 2)) & 0x0F0F0F0F0F0F0F0FUL;
        value = (value | (value >> 4)) & 0x00FF00FF00FF00FFUL;
        value = (value | (value >> 8)) & 0x0000FFFF0000FFFFUL;
        value = (value | (value >> 16)) & 0x00000000FFFFFFFFUL;
        return (long)value;
    }

    /// <summary>Great-circle distance between two (longitude, latitude) points, in metres.</summary>
    private static double Haversine((double Longitude, double Latitude) from, (double Longitude, double Latitude) to)
    {
        double fromLatitude = ToRadians(from.Latitude);
        double toLatitude = ToRadians(to.Latitude);
        double u = Math.Sin((toLatitude - fromLatitude) / 2);
        double v = Math.Sin(ToRadians(to.Longitude - from.Longitude) / 2);
        return 2 * EarthRadiusMetres * Math.Asin(Math.Sqrt(u * u + Math.Cos(fromLatitude) * Math.Cos(toLatitude) * v * v));
    }

    private static double ToRadians(double degrees) => degrees * (Math.PI / 180.0); // same as Java's Math.toRadians

    private static double MetresPer(string unit) => unit.ToLowerInvariant() switch
    {
        "m" => 1,
        "km" => 1000,
        "mi" => 1609.34,
        "ft" => 0.3048,
        _ => throw new CommandError("ERR unsupported unit provided. please use M, KM, FT, MI"),
    };

    private static double ParseCoordinate(string text)
    {
        if (double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out double value))
        {
            return value;
        }
        throw new CommandError("ERR value is not a valid float");
    }
}
