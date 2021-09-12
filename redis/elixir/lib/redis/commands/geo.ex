defmodule Redis.Commands.Geo do
  @moduledoc """
  Locations live in an ordinary sorted set. Each score is a 52-bit geohash made
  by interleaving the bits of the latitude and longitude, so places that are
  close together tend to get scores that are close together.
  """

  import Bitwise

  alias Redis.{Args, Db, Num, Resp, SortedSet, Text}

  @min_latitude -85.05112878
  @max_latitude 85.05112878
  @min_longitude -180.0
  @max_longitude 180.0
  @latitude_range @max_latitude - @min_latitude
  @longitude_range @max_longitude - @min_longitude
  # 26 bits for each coordinate
  @cells 67_108_864.0
  @last_cell 67_108_863

  # The exact radius Redis uses, so our distances agree with theirs to the millimetre.
  @earth_radius_metres 6372797.560856
  @degrees_to_radians 0.017453292519943295

  def geoadd(state, _pid, args) do
    key = Args.at(args, 1)
    triples = Enum.drop(args, 2)
    if triples == [] or rem(length(triples), 3) != 0, do: raise(Redis.WrongArity)

    scored =
      for [longitude_text, latitude_text, member] <- Enum.chunk_every(triples, 3) do
        longitude = parse_coordinate(longitude_text)
        latitude = parse_coordinate(latitude_text)

        if not in_range?(longitude, @min_longitude, @max_longitude) or
             not in_range?(latitude, @min_latitude, @max_latitude) do
          Args.error!(
            "ERR invalid longitude,latitude pair " <>
              Num.fixed(longitude, 6) <> "," <> Num.fixed(latitude, 6)
          )
        end

        {member, :erlang.float(encode(longitude, latitude))}
      end

    set = Db.get_typed(state, key, :zset) || SortedSet.new()

    {added, set} =
      Enum.reduce(scored, {0, set}, fn {member, score}, {count, acc} ->
        case SortedSet.add(acc, member, score) do
          {true, acc} -> {count + 1, acc}
          {false, acc} -> {count, acc}
        end
      end)

    {:reply, Resp.integer(added), Db.put(state, key, {:zset, set})}
  end

  defp in_range?(value, min, max) when is_float(value), do: value >= min and value <= max
  defp in_range?(_infinite, _min, _max), do: false

  def geopos(state, _pid, args) do
    set = Db.get_typed(state, Args.at(args, 1), :zset)

    positions =
      for member <- Enum.drop(args, 2) do
        case set && SortedSet.score(set, member) do
          score when is_float(score) ->
            {longitude, latitude} = decode(trunc(score))
            Resp.bulk_array([Num.format_number(longitude), Num.format_number(latitude)])

          _ ->
            Resp.null_array()
        end
      end

    {:reply, Resp.array(positions), state}
  end

  def geodist(state, _pid, args) do
    set = Db.get_typed(state, Args.at(args, 1), :zset)
    unit = if length(args) > 4, do: metres_per(Args.at(args, 4)), else: 1.0
    first = set && SortedSet.score(set, Args.at(args, 2))
    second = set && SortedSet.score(set, Args.at(args, 3))

    if is_float(first) and is_float(second) do
      metres = haversine(decode(trunc(first)), decode(trunc(second)))
      {:reply, Resp.bulk(Num.fixed(metres / unit, 4)), state}
    else
      {:reply, Resp.null_bulk(), state}
    end
  end

  @doc "Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for."
  def geosearch(state, _pid, args) do
    {centre, radius} = search_options(args, 2, nil, nil)
    if centre == nil or radius == nil, do: Args.error!("ERR syntax error")

    found =
      case Db.get_typed(state, Args.at(args, 1), :zset) do
        nil ->
          []

        set ->
          for {member, score} <- SortedSet.to_list(set),
              is_float(score),
              haversine(centre, decode(trunc(score))) <= radius,
              do: member
      end

    {:reply, Resp.bulk_array(found), state}
  end

  defp search_options(args, i, centre, radius) do
    case Enum.at(args, i) do
      nil ->
        {centre, radius}

      option ->
        case Text.upcase(option) do
          "FROMLONLAT" ->
            longitude = finite_coordinate(Args.at(args, i + 1))
            latitude = finite_coordinate(Args.at(args, i + 2))
            search_options(args, i + 3, {longitude, latitude}, radius)

          "BYRADIUS" ->
            distance = finite_coordinate(Args.at(args, i + 1))
            metres = distance * metres_per(Args.at(args, i + 2))
            search_options(args, i + 3, centre, metres)

          # ASC, DESC and friends don't change which members match
          _ ->
            search_options(args, i + 1, centre, radius)
        end
    end
  end

  @doc "The geohash score for a point."
  def encode(longitude, latitude) do
    latitude_cell = cell(latitude - @min_latitude, @latitude_range)
    longitude_cell = cell(longitude - @min_longitude, @longitude_range)
    spread_bits(latitude_cell) ||| spread_bits(longitude_cell) <<< 1
  end

  @doc "Gives back {longitude, latitude}: the middle of the cell the score points to."
  def decode(score) do
    latitude_cell = gather_bits(score)
    longitude_cell = gather_bits(score >>> 1)
    latitude = @min_latitude + @latitude_range * (latitude_cell + 0.5) / @cells
    longitude = @min_longitude + @longitude_range * (longitude_cell + 0.5) / @cells
    {longitude, latitude}
  end

  defp cell(offset, range), do: min(trunc(@cells * offset / range), @last_cell)

  # Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate.
  defp spread_bits(value) do
    value = value &&& 0xFFFFFFFF
    value = (value ||| value <<< 16) &&& 0x0000FFFF0000FFFF
    value = (value ||| value <<< 8) &&& 0x00FF00FF00FF00FF
    value = (value ||| value <<< 4) &&& 0x0F0F0F0F0F0F0F0F
    value = (value ||| value <<< 2) &&& 0x3333333333333333
    (value ||| value <<< 1) &&& 0x5555555555555555
  end

  # The reverse of spread_bits: picks out the even bits and packs them together.
  defp gather_bits(value) do
    value = value &&& 0x5555555555555555
    value = (value ||| value >>> 1) &&& 0x3333333333333333
    value = (value ||| value >>> 2) &&& 0x0F0F0F0F0F0F0F0F
    value = (value ||| value >>> 4) &&& 0x00FF00FF00FF00FF
    value = (value ||| value >>> 8) &&& 0x0000FFFF0000FFFF
    (value ||| value >>> 16) &&& 0x00000000FFFFFFFF
  end

  # Great-circle distance between two {longitude, latitude} points, in metres.
  defp haversine({from_longitude, from_latitude}, {to_longitude, to_latitude}) do
    from_lat = from_latitude * @degrees_to_radians
    to_lat = to_latitude * @degrees_to_radians
    u = :math.sin((to_lat - from_lat) / 2)
    v = :math.sin((to_longitude - from_longitude) * @degrees_to_radians / 2)

    2 * @earth_radius_metres *
      :math.asin(:math.sqrt(u * u + :math.cos(from_lat) * :math.cos(to_lat) * v * v))
  end

  defp metres_per(unit) do
    case Text.downcase(unit) do
      "m" -> 1.0
      "km" -> 1000.0
      "mi" -> 1609.34
      "ft" -> 0.3048
      _ -> Args.error!("ERR unsupported unit provided. please use M, KM, FT, MI")
    end
  end

  # A float, :inf or :neg_inf.
  defp parse_coordinate(text) do
    case Num.parse_double(text) do
      {:ok, :nan} -> Args.error!("ERR value is not a valid float")
      {:ok, value} -> value
      :error -> Args.error!("ERR value is not a valid float")
    end
  end

  defp finite_coordinate(text) do
    case parse_coordinate(text) do
      value when is_float(value) -> value
      _ -> Args.error!("ERR value is not a valid float")
    end
  end
end
