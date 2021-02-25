#include "geo.h"

#include <math.h>

#define LATITUDE_RANGE (GEO_MAX_LATITUDE - GEO_MIN_LATITUDE)
#define LONGITUDE_RANGE (GEO_MAX_LONGITUDE - GEO_MIN_LONGITUDE)
#define CELLS ((double)(1 << 26)) /* 26 bits for each coordinate */

/* The exact radius Redis uses, so our distances agree with theirs to the millimetre. */
#define EARTH_RADIUS_METRES 6372797.560856
#define DEGREES_TO_RADIANS 0.017453292519943295

static uint64_t cell(double offset, double range) {
    int64_t value = (int64_t)(CELLS * offset / range);
    int64_t last = (int64_t)CELLS - 1;
    return (uint64_t)(value < last ? value : last);
}

/* Moves bit n of a 32-bit value to bit 2n, leaving gaps for the other coordinate. */
static uint64_t spread_bits(uint64_t v) {
    v &= 0xFFFFFFFFULL;
    v = (v | (v << 16)) & 0x0000FFFF0000FFFFULL;
    v = (v | (v << 8)) & 0x00FF00FF00FF00FFULL;
    v = (v | (v << 4)) & 0x0F0F0F0F0F0F0F0FULL;
    v = (v | (v << 2)) & 0x3333333333333333ULL;
    v = (v | (v << 1)) & 0x5555555555555555ULL;
    return v;
}

/* The reverse of spread_bits: picks out the even bits and packs them together. */
static uint64_t gather_bits(uint64_t v) {
    v &= 0x5555555555555555ULL;
    v = (v | (v >> 1)) & 0x3333333333333333ULL;
    v = (v | (v >> 2)) & 0x0F0F0F0F0F0F0F0FULL;
    v = (v | (v >> 4)) & 0x00FF00FF00FF00FFULL;
    v = (v | (v >> 8)) & 0x0000FFFF0000FFFFULL;
    v = (v | (v >> 16)) & 0x00000000FFFFFFFFULL;
    return v;
}

uint64_t geo_encode(double longitude, double latitude) {
    uint64_t latitude_cell = cell(latitude - GEO_MIN_LATITUDE, LATITUDE_RANGE);
    uint64_t longitude_cell = cell(longitude - GEO_MIN_LONGITUDE, LONGITUDE_RANGE);
    return spread_bits(latitude_cell) | (spread_bits(longitude_cell) << 1);
}

void geo_decode(uint64_t score, double *longitude, double *latitude) {
    uint64_t latitude_cell = gather_bits(score);
    uint64_t longitude_cell = gather_bits(score >> 1);
    *latitude = GEO_MIN_LATITUDE + LATITUDE_RANGE * ((double)latitude_cell + 0.5) / CELLS;
    *longitude = GEO_MIN_LONGITUDE + LONGITUDE_RANGE * ((double)longitude_cell + 0.5) / CELLS;
}

double geo_distance(double lon1, double lat1, double lon2, double lat2) {
    double from_latitude = lat1 * DEGREES_TO_RADIANS;
    double to_latitude = lat2 * DEGREES_TO_RADIANS;
    double u = sin((to_latitude - from_latitude) / 2);
    double v = sin((lon2 - lon1) * DEGREES_TO_RADIANS / 2);
    return 2 * EARTH_RADIUS_METRES * asin(sqrt(u * u + cos(from_latitude) * cos(to_latitude) * v * v));
}
