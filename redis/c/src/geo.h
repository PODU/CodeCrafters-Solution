#ifndef REDIS_GEO_H
#define REDIS_GEO_H

#include <stdint.h>

/*
 * Locations live in an ordinary sorted set. Each score is a 52-bit geohash made
 * by interleaving the bits of the latitude and longitude, so places that are
 * close together tend to get scores that are close together.
 */
#define GEO_MIN_LATITUDE (-85.05112878)
#define GEO_MAX_LATITUDE 85.05112878
#define GEO_MIN_LONGITUDE (-180.0)
#define GEO_MAX_LONGITUDE 180.0

uint64_t geo_encode(double longitude, double latitude);
/* The middle of the cell the score points to. */
void geo_decode(uint64_t score, double *longitude, double *latitude);
/* Great-circle distance between two points, in metres. */
double geo_distance(double lon1, double lat1, double lon2, double lat2);

#endif
