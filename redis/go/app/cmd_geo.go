package main

import (
	"fmt"
	"math"
	"strings"
)

// Locations live in an ordinary sorted set. Each score is a 52-bit geohash
// made by interleaving the bits of the latitude and longitude, so places that
// are close together tend to get scores that are close together.
const (
	minLatitude    = -85.05112878
	maxLatitude    = 85.05112878
	minLongitude   = -180.0
	maxLongitude   = 180.0
	latitudeRange  = maxLatitude - minLatitude
	longitudeRange = maxLongitude - minLongitude
	geoCells       = float64(1 << 26) // 26 bits for each coordinate

	// The exact radius Redis uses, so our distances agree with theirs to the millimetre.
	earthRadiusMetres = 6372797.560856
)

func (s *server) geoCommands() map[string]handler {
	return map[string]handler{
		"GEOADD":    s.geoadd,
		"GEOPOS":    s.geopos,
		"GEODIST":   s.geodist,
		"GEOSEARCH": s.geosearch,
	}
}

func (s *server) geoadd(c *client, args []string) []byte {
	key := arg(args, 1)
	triples := argsFrom(args, 2)
	if len(triples) == 0 || len(triples)%3 != 0 {
		panic(arityError{})
	}

	scores := make([]uint64, len(triples)/3)
	for i := range scores {
		longitude := parseCoordinate(triples[i*3])
		latitude := parseCoordinate(triples[i*3+1])
		if longitude < minLongitude || longitude > maxLongitude ||
			latitude < minLatitude || latitude > maxLatitude {
			panic(commandError(fmt.Sprintf("ERR invalid longitude,latitude pair %f,%f", longitude, latitude)))
		}
		scores[i] = geoEncode(longitude, latitude)
	}

	set, _ := getAs[*sortedSet](s.db, key)
	if set == nil {
		set = newSortedSet()
		s.db.put(key, set)
	}
	var added int64
	for i, score := range scores {
		if set.add(triples[i*3+2], float64(score)) {
			added++
		}
	}
	s.db.touch(key)
	return integer(added)
}

func (s *server) geopos(c *client, args []string) []byte {
	set, _ := getAs[*sortedSet](s.db, arg(args, 1))
	positions := [][]byte{}
	for _, member := range args[2:] {
		var score float64
		found := false
		if set != nil {
			score, found = set.score(member)
		}
		if !found {
			positions = append(positions, replyNullArray)
			continue
		}
		longitude, latitude := geoDecode(uint64(score))
		positions = append(positions, bulkArray([]string{formatNumber(longitude), formatNumber(latitude)}))
	}
	return array(positions)
}

func (s *server) geodist(c *client, args []string) []byte {
	set, _ := getAs[*sortedSet](s.db, arg(args, 1))
	unit := 1.0
	if len(args) > 4 {
		unit = metresPer(args[4])
	}
	if set == nil {
		return replyNullBulk
	}
	first, ok1 := set.score(arg(args, 2))
	second, ok2 := set.score(arg(args, 3))
	if !ok1 || !ok2 {
		return replyNullBulk
	}
	lon1, lat1 := geoDecode(uint64(first))
	lon2, lat2 := geoDecode(uint64(second))
	return bulk(fmt.Sprintf("%.4f", haversine(lon1, lat1, lon2, lat2)/unit))
}

// geosearch handles only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for.
func (s *server) geosearch(c *client, args []string) []byte {
	var centreLon, centreLat, radiusMetres float64
	haveCentre, haveRadius := false, false
	for i := 2; i < len(args); i++ {
		switch strings.ToUpper(args[i]) {
		case "FROMLONLAT":
			centreLon = parseCoordinate(arg(args, i+1))
			centreLat = parseCoordinate(arg(args, i+2))
			haveCentre = true
			i += 2
		case "BYRADIUS":
			radiusMetres = parseCoordinate(arg(args, i+1)) * metresPer(arg(args, i+2))
			haveRadius = true
			i += 2
		}
		// ASC, DESC and friends don't change which members match.
	}
	if !haveCentre || !haveRadius {
		panic(commandError("ERR syntax error"))
	}

	set, _ := getAs[*sortedSet](s.db, arg(args, 1))
	found := []string{}
	if set != nil {
		for _, m := range set.ordered {
			lon, lat := geoDecode(uint64(m.score))
			if haversine(centreLon, centreLat, lon, lat) <= radiusMetres {
				found = append(found, m.name)
			}
		}
	}
	return bulkArray(found)
}

func geoEncode(longitude, latitude float64) uint64 {
	latitudeCell := geoCell(latitude-minLatitude, latitudeRange)
	longitudeCell := geoCell(longitude-minLongitude, longitudeRange)
	return spreadBits(latitudeCell) | (spreadBits(longitudeCell) << 1)
}

// geoDecode gives back the middle of the cell the score points to.
func geoDecode(score uint64) (longitude, latitude float64) {
	latitudeCell := gatherBits(score)
	longitudeCell := gatherBits(score >> 1)
	latitude = minLatitude + latitudeRange*(float64(latitudeCell)+0.5)/geoCells
	longitude = minLongitude + longitudeRange*(float64(longitudeCell)+0.5)/geoCells
	return longitude, latitude
}

func geoCell(offset, span float64) uint64 {
	return uint64(min(int64(geoCells*offset/span), int64(geoCells)-1))
}

// spreadBits moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate.
func spreadBits(v uint64) uint64 {
	v &= 0xFFFFFFFF
	v = (v | (v << 16)) & 0x0000FFFF0000FFFF
	v = (v | (v << 8)) & 0x00FF00FF00FF00FF
	v = (v | (v << 4)) & 0x0F0F0F0F0F0F0F0F
	v = (v | (v << 2)) & 0x3333333333333333
	v = (v | (v << 1)) & 0x5555555555555555
	return v
}

// gatherBits is the reverse of spreadBits: it picks out the even bits and packs them together.
func gatherBits(v uint64) uint64 {
	v &= 0x5555555555555555
	v = (v | (v >> 1)) & 0x3333333333333333
	v = (v | (v >> 2)) & 0x0F0F0F0F0F0F0F0F
	v = (v | (v >> 4)) & 0x00FF00FF00FF00FF
	v = (v | (v >> 8)) & 0x0000FFFF0000FFFF
	v = (v | (v >> 16)) & 0x00000000FFFFFFFF
	return v
}

func toRadians(degrees float64) float64 {
	return degrees * (math.Pi / 180)
}

// haversine is the great-circle distance between two points, in metres.
func haversine(fromLon, fromLat, toLon, toLat float64) float64 {
	fromLatitude := toRadians(fromLat)
	toLatitude := toRadians(toLat)
	u := math.Sin((toLatitude - fromLatitude) / 2)
	v := math.Sin(toRadians(toLon-fromLon) / 2)
	return 2 * earthRadiusMetres * math.Asin(math.Sqrt(u*u+math.Cos(fromLatitude)*math.Cos(toLatitude)*v*v))
}

func metresPer(unit string) float64 {
	switch strings.ToLower(unit) {
	case "m":
		return 1
	case "km":
		return 1000
	case "mi":
		return 1609.34
	case "ft":
		return 0.3048
	}
	panic(commandError("ERR unsupported unit provided. please use M, KM, FT, MI"))
}

func parseCoordinate(text string) float64 {
	v, ok := parseFloat(text)
	if !ok {
		panic(commandError("ERR value is not a valid float"))
	}
	return v
}
