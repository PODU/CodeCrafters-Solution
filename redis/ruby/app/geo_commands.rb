# frozen_string_literal: true

require_relative "errors"
require_relative "numbers"
require_relative "resp"
require_relative "zset"

# Locations live in an ordinary sorted set. Each score is a 52-bit geohash made
# by interleaving the bits of the latitude and longitude, so places that are
# close together tend to get scores that are close together.
class GeoCommands
  MIN_LATITUDE = -85.05112878
  MAX_LATITUDE = 85.05112878
  MIN_LONGITUDE = -180.0
  MAX_LONGITUDE = 180.0
  LATITUDE_RANGE = MAX_LATITUDE - MIN_LATITUDE
  LONGITUDE_RANGE = MAX_LONGITUDE - MIN_LONGITUDE
  CELLS = (1 << 26).to_f # 26 bits for each coordinate

  # The exact radius Redis uses, so our distances agree with theirs to the millimetre.
  EARTH_RADIUS_METRES = 6372797.560856
  DEGREES_TO_RADIANS = 0.017453292519943295 # what Java's Math.toRadians multiplies by

  def self.encode(longitude, latitude)
    latitude_cell = cell(latitude - MIN_LATITUDE, LATITUDE_RANGE)
    longitude_cell = cell(longitude - MIN_LONGITUDE, LONGITUDE_RANGE)
    spread_bits(latitude_cell) | (spread_bits(longitude_cell) << 1)
  end

  # Gives back [longitude, latitude]: the middle of the cell the score points to.
  def self.decode(score)
    latitude_cell = gather_bits(score)
    longitude_cell = gather_bits(score >> 1)
    latitude = MIN_LATITUDE + (LATITUDE_RANGE * (latitude_cell + 0.5) / CELLS)
    longitude = MIN_LONGITUDE + (LONGITUDE_RANGE * (longitude_cell + 0.5) / CELLS)
    [longitude, latitude]
  end

  def self.cell(offset, range)
    [Numbers.to_long(CELLS * offset / range), CELLS.to_i - 1].min
  end

  # Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate.
  def self.spread_bits(value)
    value &= 0xFFFFFFFF
    value = (value | (value << 16)) & 0x0000FFFF0000FFFF
    value = (value | (value << 8)) & 0x00FF00FF00FF00FF
    value = (value | (value << 4)) & 0x0F0F0F0F0F0F0F0F
    value = (value | (value << 2)) & 0x3333333333333333
    (value | (value << 1)) & 0x5555555555555555
  end

  # The reverse of spread_bits: picks out the even bits and packs them together.
  def self.gather_bits(value)
    value &= 0x5555555555555555
    value = (value | (value >> 1)) & 0x3333333333333333
    value = (value | (value >> 2)) & 0x0F0F0F0F0F0F0F0F
    value = (value | (value >> 4)) & 0x00FF00FF00FF00FF
    value = (value | (value >> 8)) & 0x0000FFFF0000FFFF
    (value | (value >> 16)) & 0x00000000FFFFFFFF
  end

  # Great-circle distance between two [longitude, latitude] points, in metres.
  def self.haversine(from, to)
    from_latitude = from[1] * DEGREES_TO_RADIANS
    to_latitude = to[1] * DEGREES_TO_RADIANS
    u = Math.sin((to_latitude - from_latitude) / 2)
    v = Math.sin((to[0] - from[0]) * DEGREES_TO_RADIANS / 2)
    2 * EARTH_RADIUS_METRES *
      Math.asin(Math.sqrt((u * u) + (Math.cos(from_latitude) * Math.cos(to_latitude) * v * v)))
  end

  def self.metres_per(unit)
    case unit.downcase
    when "m" then 1.0
    when "km" then 1000.0
    when "mi" then 1609.34
    when "ft" then 0.3048
    else raise CommandError, "ERR unsupported unit provided. please use M, KM, FT, MI"
    end
  end

  def self.parse_coordinate(text)
    Numbers.parse_double(text)
  rescue NotAFloat
    raise CommandError, "ERR value is not a valid float"
  end

  def initialize(db)
    @db = db
  end

  def register(handlers)
    handlers["GEOADD"] = method(:add)
    handlers["GEOPOS"] = method(:position)
    handlers["GEODIST"] = method(:distance)
    handlers["GEOSEARCH"] = method(:search)
  end

  private

  def add(_client, args)
    key = args.fetch(1)
    triples = args.drop(2)
    raise WrongArity if triples.empty? || (triples.size % 3) != 0

    scores = triples.each_slice(3).map do |longitude_text, latitude_text, _member|
      longitude = GeoCommands.parse_coordinate(longitude_text)
      latitude = GeoCommands.parse_coordinate(latitude_text)
      if longitude < MIN_LONGITUDE || longitude > MAX_LONGITUDE ||
         latitude < MIN_LATITUDE || latitude > MAX_LATITUDE
        raise CommandError, "ERR invalid longitude,latitude pair " \
                            "#{Numbers.format_fixed(longitude, 6)},#{Numbers.format_fixed(latitude, 6)}"
      end
      GeoCommands.encode(longitude, latitude)
    end

    set = @db.get_typed(key, ZSet)
    if set.nil?
      set = ZSet.new
      @db.put(key, set)
    end
    added = 0
    scores.each_with_index do |score, i|
      added += 1 if set.add(triples[(i * 3) + 2], score.to_f)
    end
    @db.touch(key)
    Resp.integer(added)
  end

  def position(_client, args)
    set = @db.get_typed(args.fetch(1), ZSet)
    positions = args.drop(2).map do |member|
      score = set&.score(member)
      if score.nil?
        Resp::NULL_ARRAY
      else
        longitude, latitude = GeoCommands.decode(Numbers.to_long(score))
        Resp.bulk_array([Numbers.format_number(longitude), Numbers.format_number(latitude)])
      end
    end
    Resp.array(positions)
  end

  def distance(_client, args)
    set = @db.get_typed(args.fetch(1), ZSet)
    unit = args.size > 4 ? GeoCommands.metres_per(args[4]) : 1.0
    first = set&.score(args.fetch(2))
    second = set&.score(args.fetch(3))
    return Resp::NULL_BULK if first.nil? || second.nil?

    metres = GeoCommands.haversine(GeoCommands.decode(Numbers.to_long(first)),
                                   GeoCommands.decode(Numbers.to_long(second)))
    Resp.bulk(Numbers.format_fixed(metres / unit, 4))
  end

  # Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for.
  def search(_client, args)
    centre = nil
    radius_metres = nil
    i = 2
    while i < args.size
      case args[i].upcase
      when "FROMLONLAT"
        centre = [GeoCommands.parse_coordinate(args.fetch(i + 1)),
                  GeoCommands.parse_coordinate(args.fetch(i + 2))]
        i += 2
      when "BYRADIUS"
        radius_metres = GeoCommands.parse_coordinate(args.fetch(i + 1)) *
                        GeoCommands.metres_per(args.fetch(i + 2))
        i += 2
      end
      # Anything else (ASC, DESC and friends) doesn't change which members match.
      i += 1
    end
    raise CommandError, "ERR syntax error" if centre.nil? || radius_metres.nil?

    set = @db.get_typed(args.fetch(1), ZSet)
    found = []
    set&.scores&.each do |member, score|
      found << member if GeoCommands.haversine(centre, GeoCommands.decode(Numbers.to_long(score))) <= radius_metres
    end
    Resp.bulk_array(found)
  end
end
