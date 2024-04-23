#include "sorted_set_commands.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <optional>
#include <string>
#include <vector>

#include "database.hpp"
#include "list_commands.hpp"
#include "resp.hpp"
#include "util.hpp"

namespace {

double parseScore(const std::string& text) {
    std::string lower = toLower(text);
    if (lower == "inf" || lower == "+inf") {
        return std::numeric_limits<double>::infinity();
    }
    if (lower == "-inf") {
        return -std::numeric_limits<double>::infinity();
    }
    std::optional<double> score = parseDouble(text);
    if (!score || std::isnan(*score)) {
        throw CommandError("ERR value is not a valid float");
    }
    return *score;
}

}  // namespace

SortedSetCommands::SortedSetCommands(Database& db) : db_(db) {}

void SortedSetCommands::registerInto(HandlerMap& handlers) {
    handlers["ZADD"] = [this](Client&, const Args& args) { return add(args); };
    handlers["ZRANK"] = [this](Client&, const Args& args) -> Reply {
        const SortedSet* set = db_.get<SortedSet>(arg(args, 1));
        if (set == nullptr) {
            return resp::NULL_BULK;
        }
        std::optional<std::int64_t> rank = set->rank(arg(args, 2));
        return rank ? resp::integer(*rank) : resp::NULL_BULK;
    };
    handlers["ZRANGE"] = [this](Client&, const Args& args) { return range(args); };
    handlers["ZCARD"] = [this](Client&, const Args& args) -> Reply {
        const SortedSet* set = db_.get<SortedSet>(arg(args, 1));
        return resp::integer(set ? static_cast<std::int64_t>(set->size()) : 0);
    };
    handlers["ZSCORE"] = [this](Client&, const Args& args) -> Reply {
        const SortedSet* set = db_.get<SortedSet>(arg(args, 1));
        if (set == nullptr) {
            return resp::NULL_BULK;
        }
        std::optional<double> score = set->score(arg(args, 2));
        return score ? resp::bulk(formatNumber(*score)) : resp::NULL_BULK;
    };
    handlers["ZREM"] = [this](Client&, const Args& args) { return remove(args); };
}

Reply SortedSetCommands::add(const Args& args) {
    const std::string& key = arg(args, 1);
    std::size_t pairCount = args.size() - 2;
    if (pairCount == 0 || pairCount % 2 != 0) {
        throw WrongArgCount();
    }

    // Parse every score first so a bad one leaves the set untouched.
    std::vector<double> scores;
    for (std::size_t i = 2; i < args.size(); i += 2) {
        scores.push_back(parseScore(args[i]));
    }

    SortedSet* set = db_.get<SortedSet>(key);
    if (set == nullptr) {
        set = &db_.create<SortedSet>(key);
    }
    std::int64_t added = 0;
    for (std::size_t i = 0; i < scores.size(); i++) {
        if (set->add(args[2 + i * 2 + 1], scores[i])) {
            added++;
        }
    }
    db_.touch(key);
    return resp::integer(added);
}

Reply SortedSetCommands::range(const Args& args) {
    const SortedSet* set = db_.get<SortedSet>(arg(args, 1));
    if (set == nullptr) {
        return resp::EMPTY_ARRAY;
    }
    std::int64_t start = parseLong(arg(args, 2));
    std::int64_t stop = parseLong(arg(args, 3));
    auto bounds = resolveRange(start, stop, static_cast<std::int64_t>(set->size()));
    if (!bounds) {
        return resp::EMPTY_ARRAY;
    }
    return resp::bulkArray(set->range(bounds->first, bounds->second));
}

Reply SortedSetCommands::remove(const Args& args) {
    const std::string& key = arg(args, 1);
    SortedSet* set = db_.get<SortedSet>(key);
    if (set == nullptr) {
        return resp::integer(0);
    }
    std::int64_t removed = 0;
    for (std::size_t i = 2; i < args.size(); i++) {
        if (set->remove(args[i])) {
            removed++;
        }
    }
    if (set->size() == 0) {
        db_.remove(key);
    } else if (removed > 0) {
        db_.touch(key);
    }
    return resp::integer(removed);
}

namespace {

constexpr double kMinLatitude = -85.05112878;
constexpr double kMaxLatitude = 85.05112878;
constexpr double kMinLongitude = -180;
constexpr double kMaxLongitude = 180;
constexpr double kLatitudeRange = kMaxLatitude - kMinLatitude;
constexpr double kLongitudeRange = kMaxLongitude - kMinLongitude;
constexpr double kCells = 1 << 26;  // 26 bits for each coordinate

// The exact radius Redis uses, so our distances agree with theirs to the millimetre.
constexpr double kEarthRadiusMetres = 6372797.560856;
constexpr double kDegreesToRadians = 0.017453292519943295;

struct Point {
    double longitude;
    double latitude;
};

std::int64_t cell(double offset, double range) {
    return std::min(static_cast<std::int64_t>(kCells * offset / range), static_cast<std::int64_t>(kCells) - 1);
}

/// Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate.
std::uint64_t spreadBits(std::uint64_t value) {
    value &= 0xFFFFFFFFULL;
    value = (value | (value << 16)) & 0x0000FFFF0000FFFFULL;
    value = (value | (value << 8)) & 0x00FF00FF00FF00FFULL;
    value = (value | (value << 4)) & 0x0F0F0F0F0F0F0F0FULL;
    value = (value | (value << 2)) & 0x3333333333333333ULL;
    value = (value | (value << 1)) & 0x5555555555555555ULL;
    return value;
}

/// The reverse of spreadBits: picks out the even bits and packs them together.
std::uint64_t gatherBits(std::uint64_t value) {
    value &= 0x5555555555555555ULL;
    value = (value | (value >> 1)) & 0x3333333333333333ULL;
    value = (value | (value >> 2)) & 0x0F0F0F0F0F0F0F0FULL;
    value = (value | (value >> 4)) & 0x00FF00FF00FF00FFULL;
    value = (value | (value >> 8)) & 0x0000FFFF0000FFFFULL;
    value = (value | (value >> 16)) & 0x00000000FFFFFFFFULL;
    return value;
}

std::int64_t encode(double longitude, double latitude) {
    auto latitudeCell = static_cast<std::uint64_t>(cell(latitude - kMinLatitude, kLatitudeRange));
    auto longitudeCell = static_cast<std::uint64_t>(cell(longitude - kMinLongitude, kLongitudeRange));
    return static_cast<std::int64_t>(spreadBits(latitudeCell) | (spreadBits(longitudeCell) << 1));
}

/// The middle of the cell the score points to.
Point decode(double score) {
    auto bits = static_cast<std::uint64_t>(static_cast<std::int64_t>(score));
    auto latitudeCell = static_cast<double>(gatherBits(bits));
    auto longitudeCell = static_cast<double>(gatherBits(bits >> 1));
    double latitude = kMinLatitude + kLatitudeRange * (latitudeCell + 0.5) / kCells;
    double longitude = kMinLongitude + kLongitudeRange * (longitudeCell + 0.5) / kCells;
    return Point{longitude, latitude};
}

/// Great-circle distance between two points, in metres.
double haversine(Point from, Point to) {
    double fromLatitude = from.latitude * kDegreesToRadians;
    double toLatitude = to.latitude * kDegreesToRadians;
    double u = std::sin((toLatitude - fromLatitude) / 2);
    double v = std::sin((to.longitude - from.longitude) * kDegreesToRadians / 2);
    return 2 * kEarthRadiusMetres *
           std::asin(std::sqrt(u * u + std::cos(fromLatitude) * std::cos(toLatitude) * v * v));
}

double metresPer(const std::string& unit) {
    std::string lower = toLower(unit);
    if (lower == "m") {
        return 1;
    }
    if (lower == "km") {
        return 1000;
    }
    if (lower == "mi") {
        return 1609.34;
    }
    if (lower == "ft") {
        return 0.3048;
    }
    throw CommandError("ERR unsupported unit provided. please use M, KM, FT, MI");
}

double parseCoordinate(const std::string& text) {
    std::optional<double> value = parseDouble(text);
    if (!value) {
        throw CommandError("ERR value is not a valid float");
    }
    return *value;
}

}  // namespace

GeoCommands::GeoCommands(Database& db) : db_(db) {}

void GeoCommands::registerInto(HandlerMap& handlers) {
    handlers["GEOADD"] = [this](Client&, const Args& args) { return add(args); };
    handlers["GEOPOS"] = [this](Client&, const Args& args) { return position(args); };
    handlers["GEODIST"] = [this](Client&, const Args& args) { return distance(args); };
    handlers["GEOSEARCH"] = [this](Client&, const Args& args) { return search(args); };
}

Reply GeoCommands::add(const Args& args) {
    const std::string& key = arg(args, 1);
    std::size_t valueCount = args.size() - 2;
    if (valueCount == 0 || valueCount % 3 != 0) {
        throw WrongArgCount();
    }

    std::vector<std::int64_t> scores;
    for (std::size_t i = 2; i < args.size(); i += 3) {
        double longitude = parseCoordinate(args[i]);
        double latitude = parseCoordinate(args[i + 1]);
        if (longitude < kMinLongitude || longitude > kMaxLongitude || latitude < kMinLatitude ||
            latitude > kMaxLatitude) {
            throw CommandError("ERR invalid longitude,latitude pair " + formatFixed(longitude, 6) + "," +
                               formatFixed(latitude, 6));
        }
        scores.push_back(encode(longitude, latitude));
    }

    SortedSet* set = db_.get<SortedSet>(key);
    if (set == nullptr) {
        set = &db_.create<SortedSet>(key);
    }
    std::int64_t added = 0;
    for (std::size_t i = 0; i < scores.size(); i++) {
        if (set->add(args[2 + i * 3 + 2], static_cast<double>(scores[i]))) {
            added++;
        }
    }
    db_.touch(key);
    return resp::integer(added);
}

Reply GeoCommands::position(const Args& args) {
    const SortedSet* set = db_.get<SortedSet>(arg(args, 1));
    std::vector<std::string> positions;
    for (std::size_t i = 2; i < args.size(); i++) {
        std::optional<double> score = set ? set->score(args[i]) : std::nullopt;
        if (!score) {
            positions.push_back(resp::NULL_ARRAY);
        } else {
            Point point = decode(*score);
            positions.push_back(resp::bulkArray({formatNumber(point.longitude), formatNumber(point.latitude)}));
        }
    }
    return resp::array(positions);
}

Reply GeoCommands::distance(const Args& args) {
    const SortedSet* set = db_.get<SortedSet>(arg(args, 1));
    double unit = args.size() > 4 ? metresPer(args[4]) : 1;
    std::optional<double> first;
    std::optional<double> second;
    if (set != nullptr) {
        first = set->score(arg(args, 2));
        second = set->score(arg(args, 3));
    }
    if (!first || !second) {
        return resp::NULL_BULK;
    }
    double metres = haversine(decode(*first), decode(*second));
    return resp::bulk(formatFixed(metres / unit, 4));
}

/// Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for.
Reply GeoCommands::search(const Args& args) {
    std::optional<Point> centre;
    std::optional<double> radiusMetres;
    for (std::size_t i = 2; i < args.size(); i++) {
        std::string option = toUpper(args[i]);
        if (option == "FROMLONLAT") {
            double longitude = parseCoordinate(arg(args, i + 1));
            double latitude = parseCoordinate(arg(args, i + 2));
            centre = Point{longitude, latitude};
            i += 2;
        } else if (option == "BYRADIUS") {
            double radius = parseCoordinate(arg(args, i + 1));
            double unit = metresPer(arg(args, i + 2));
            radiusMetres = radius * unit;
            i += 2;
        }
        // ASC, DESC and friends don't change which members match
    }
    if (!centre || !radiusMetres) {
        throw CommandError("ERR syntax error");
    }

    const SortedSet* set = db_.get<SortedSet>(arg(args, 1));
    std::vector<std::string> found;
    if (set != nullptr) {
        for (const SortedSet::Member& member : set->ordered()) {
            if (haversine(*centre, decode(member.score)) <= *radiusMetres) {
                found.push_back(member.name);
            }
        }
    }
    return resp::bulkArray(found);
}
