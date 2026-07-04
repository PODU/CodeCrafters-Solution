<?php
// Locations live in an ordinary sorted set. Each score is a 52-bit geohash made
// by interleaving the bits of the latitude and longitude, so places that are
// close together tend to get scores that are close together.

final class GeoCommands
{
    private const MIN_LATITUDE = -85.05112878;
    private const MAX_LATITUDE = 85.05112878;
    private const MIN_LONGITUDE = -180.0;
    private const MAX_LONGITUDE = 180.0;
    private const LATITUDE_RANGE = self::MAX_LATITUDE - self::MIN_LATITUDE;
    private const LONGITUDE_RANGE = self::MAX_LONGITUDE - self::MIN_LONGITUDE;
    private const CELLS = 67108864.0; // 2^26: 26 bits for each coordinate
    private const LAST_CELL = 67108863;

    // The exact radius Redis uses, so our distances agree with theirs to the millimetre.
    private const EARTH_RADIUS_METRES = 6372797.560856;
    // Java's Math.toRadians factor, to get bit-identical results.
    private const DEGREES_TO_RADIANS = 0.017453292519943295;

    public function __construct(private Database $db)
    {
    }

    public function register(array &$handlers): void
    {
        $handlers['GEOADD'] = $this->add(...);
        $handlers['GEOPOS'] = $this->position(...);
        $handlers['GEODIST'] = $this->distance(...);
        $handlers['GEOSEARCH'] = $this->search(...);
    }

    private function set(string $key): ?SortedSet
    {
        return $this->db->getTyped($key, SortedSet::class);
    }

    private function add(Client $client, array $args): string
    {
        $key = Args::get($args, 1);
        $triples = array_slice($args, 2);
        if (count($triples) === 0 || count($triples) % 3 !== 0) {
            throw new WrongArgs();
        }

        $scores = [];
        for ($i = 0; $i < intdiv(count($triples), 3); $i++) {
            $longitude = self::parseCoordinate($triples[$i * 3]);
            $latitude = self::parseCoordinate($triples[$i * 3 + 1]);
            if ($longitude < self::MIN_LONGITUDE || $longitude > self::MAX_LONGITUDE
                || $latitude < self::MIN_LATITUDE || $latitude > self::MAX_LATITUDE) {
                throw new CommandError('ERR invalid longitude,latitude pair '
                    . Numbers::formatFixed($longitude, 6) . ',' . Numbers::formatFixed($latitude, 6));
            }
            $scores[] = self::encode($longitude, $latitude);
        }

        $set = $this->set($key);
        if ($set === null) {
            $set = new SortedSet();
            $this->db->put($key, $set);
        }
        $added = 0;
        foreach ($scores as $i => $score) {
            if ($set->add($triples[$i * 3 + 2], (float) $score)) {
                $added++;
            }
        }
        $this->db->touch($key);
        return Resp::integer($added);
    }

    private function position(Client $client, array $args): string
    {
        $set = $this->set(Args::get($args, 1));
        $positions = [];
        foreach (array_slice($args, 2) as $member) {
            $score = $set === null ? null : $set->score($member);
            if ($score === null) {
                $positions[] = Resp::NULL_ARRAY;
            } else {
                [$longitude, $latitude] = self::decode((int) $score);
                $positions[] = Resp::bulkArray([Numbers::formatNumber($longitude), Numbers::formatNumber($latitude)]);
            }
        }
        return Resp::arrayOf($positions);
    }

    private function distance(Client $client, array $args): string
    {
        $set = $this->set(Args::get($args, 1));
        $unit = count($args) > 4 ? self::metresPer($args[4]) : 1.0;
        $first = $set === null ? null : $set->score(Args::get($args, 2));
        $second = $set === null ? null : $set->score(Args::get($args, 3));
        if ($first === null || $second === null) {
            return Resp::NULL_BULK;
        }
        $metres = self::haversine(self::decode((int) $first), self::decode((int) $second));
        return Resp::bulk(Numbers::formatFixed($metres / $unit, 4));
    }

    /** Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for. */
    private function search(Client $client, array $args): string
    {
        $centre = null;
        $radiusMetres = null;
        for ($i = 2; $i < count($args); $i++) {
            switch (strtoupper($args[$i])) {
                case 'FROMLONLAT':
                    $centre = [
                        self::parseCoordinate(Args::get($args, $i + 1)),
                        self::parseCoordinate(Args::get($args, $i + 2)),
                    ];
                    $i += 2;
                    break;
                case 'BYRADIUS':
                    $radiusMetres = self::parseCoordinate(Args::get($args, $i + 1)) * self::metresPer(Args::get($args, $i + 2));
                    $i += 2;
                    break;
                default:
                    break; // ASC, DESC and friends don't change which members match
            }
        }
        if ($centre === null || $radiusMetres === null) {
            throw new CommandError('ERR syntax error');
        }

        $set = $this->set(Args::get($args, 1));
        $found = [];
        if ($set !== null) {
            foreach ($set->scores() as [$name, $score]) {
                if (self::haversine($centre, self::decode((int) $score)) <= $radiusMetres) {
                    $found[] = $name;
                }
            }
        }
        return Resp::bulkArray($found);
    }

    public static function encode(float $longitude, float $latitude): int
    {
        $latitudeCell = self::cell($latitude - self::MIN_LATITUDE, self::LATITUDE_RANGE);
        $longitudeCell = self::cell($longitude - self::MIN_LONGITUDE, self::LONGITUDE_RANGE);
        return self::spreadBits($latitudeCell) | (self::spreadBits($longitudeCell) << 1);
    }

    /** Gives back [longitude, latitude]: the middle of the cell the score points to. */
    public static function decode(int $score): array
    {
        $latitudeCell = self::gatherBits($score);
        $longitudeCell = self::gatherBits(($score >> 1) & PHP_INT_MAX);
        $latitude = self::MIN_LATITUDE + self::LATITUDE_RANGE * ($latitudeCell + 0.5) / self::CELLS;
        $longitude = self::MIN_LONGITUDE + self::LONGITUDE_RANGE * ($longitudeCell + 0.5) / self::CELLS;
        return [$longitude, $latitude];
    }

    private static function cell(float $offset, float $range): int
    {
        if (is_nan($offset)) {
            return 0; // what Java's (long) NaN gives
        }
        $scaled = self::CELLS * $offset / $range;
        if ($scaled >= self::CELLS) {
            return self::LAST_CELL;
        }
        return min((int) $scaled, self::LAST_CELL);
    }

    /** Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate. */
    private static function spreadBits(int $value): int
    {
        $value &= 0xFFFFFFFF;
        $value = ($value | ($value << 16)) & 0x0000FFFF0000FFFF;
        $value = ($value | ($value << 8)) & 0x00FF00FF00FF00FF;
        $value = ($value | ($value << 4)) & 0x0F0F0F0F0F0F0F0F;
        $value = ($value | ($value << 2)) & 0x3333333333333333;
        $value = ($value | ($value << 1)) & 0x5555555555555555;
        return $value;
    }

    /** The reverse of spreadBits: picks out the even bits and packs them together. */
    private static function gatherBits(int $value): int
    {
        // All values here are non-negative, so PHP's arithmetic >> acts like Java's >>>.
        $value &= 0x5555555555555555;
        $value = ($value | ($value >> 1)) & 0x3333333333333333;
        $value = ($value | ($value >> 2)) & 0x0F0F0F0F0F0F0F0F;
        $value = ($value | ($value >> 4)) & 0x00FF00FF00FF00FF;
        $value = ($value | ($value >> 8)) & 0x0000FFFF0000FFFF;
        $value = ($value | ($value >> 16)) & 0x00000000FFFFFFFF;
        return $value;
    }

    /** Great-circle distance between two [longitude, latitude] points, in metres. */
    private static function haversine(array $from, array $to): float
    {
        $fromLatitude = $from[1] * self::DEGREES_TO_RADIANS;
        $toLatitude = $to[1] * self::DEGREES_TO_RADIANS;
        $u = sin(($toLatitude - $fromLatitude) / 2);
        $v = sin((($to[0] - $from[0]) * self::DEGREES_TO_RADIANS) / 2);
        return 2 * self::EARTH_RADIUS_METRES * asin(sqrt($u * $u + cos($fromLatitude) * cos($toLatitude) * $v * $v));
    }

    private static function metresPer(string $unit): float
    {
        return match (strtolower($unit)) {
            'm' => 1.0,
            'km' => 1000.0,
            'mi' => 1609.34,
            'ft' => 0.3048,
            default => throw new CommandError('ERR unsupported unit provided. please use M, KM, FT, MI'),
        };
    }

    private static function parseCoordinate(string $text): float
    {
        $value = Args::parseDouble($text);
        if ($value === null) {
            throw new CommandError('ERR value is not a valid float');
        }
        return $value;
    }
}
