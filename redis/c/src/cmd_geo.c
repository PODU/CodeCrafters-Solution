#include <stdio.h>
#include <stdlib.h>

#include "commands.h"
#include "geo.h"

static bool parse_coordinate(const Str *text, double *out) {
    return parse_double(text->p, text->len, out);
}

/* 0 for an unknown unit. */
static double metres_per(const Str *unit) {
    if (str_eq_nocase(unit, "m")) {
        return 1;
    }
    if (str_eq_nocase(unit, "km")) {
        return 1000;
    }
    if (str_eq_nocase(unit, "mi")) {
        return 1609.34;
    }
    if (str_eq_nocase(unit, "ft")) {
        return 0.3048;
    }
    return 0;
}

static const char *const NOT_A_FLOAT = "ERR value is not a valid float";
static const char *const BAD_UNIT = "ERR unsupported unit provided. please use M, KM, FT, MI";

Status cmd_geoadd(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 5 || (cmd->argc - 2) % 3 != 0) {
        return ST_ARGS;
    }
    const Str *key = &cmd->argv[1];
    int triples = (cmd->argc - 2) / 3;
    uint64_t *scores = xmalloc((size_t)triples * sizeof(uint64_t));
    for (int i = 0; i < triples; i++) {
        double longitude, latitude;
        if (!parse_coordinate(&cmd->argv[2 + i * 3], &longitude) ||
            !parse_coordinate(&cmd->argv[3 + i * 3], &latitude)) {
            free(scores);
            resp_error(out, NOT_A_FLOAT);
            return ST_OK;
        }
        if (longitude < GEO_MIN_LONGITUDE || longitude > GEO_MAX_LONGITUDE ||
            latitude < GEO_MIN_LATITUDE || latitude > GEO_MAX_LATITUDE) {
            free(scores);
            buf_printf(out, "-ERR invalid longitude,latitude pair %f,%f\r\n", longitude, latitude);
            return ST_OK;
        }
        scores[i] = geo_encode(longitude, latitude);
    }

    bool wrong_type;
    Value *v = db_get_typed(key, VT_ZSET, &wrong_type);
    if (wrong_type) {
        free(scores);
        return ST_WRONGTYPE;
    }
    if (v == NULL) {
        v = db_put(key, VT_ZSET);
    }
    long long added = 0;
    for (int i = 0; i < triples; i++) {
        const Str *member = &cmd->argv[4 + i * 3];
        if (zset_add(&v->zset, member->p, member->len, (double)scores[i])) {
            added++;
        }
    }
    free(scores);
    db_touch(key);
    resp_int(out, added);
    return ST_OK;
}

Status cmd_geopos(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_ZSET);
    resp_array(out, cmd->argc - 2);
    for (int i = 2; i < cmd->argc; i++) {
        double score;
        if (v == NULL || !zset_score(&v->zset, cmd->argv[i].p, cmd->argv[i].len, &score)) {
            resp_null_array(out);
            continue;
        }
        double longitude, latitude;
        geo_decode((uint64_t)(int64_t)score, &longitude, &latitude);
        char text[400];
        resp_array(out, 2);
        size_t n = format_number(longitude, text);
        resp_bulk(out, text, n);
        n = format_number(latitude, text);
        resp_bulk(out, text, n);
    }
    return ST_OK;
}

Status cmd_geodist(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 4) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_ZSET);
    double unit = 1;
    if (cmd->argc > 4) {
        unit = metres_per(&cmd->argv[4]);
        if (unit == 0) {
            resp_error(out, BAD_UNIT);
            return ST_OK;
        }
    }
    double first, second;
    if (v == NULL || !zset_score(&v->zset, cmd->argv[2].p, cmd->argv[2].len, &first) ||
        !zset_score(&v->zset, cmd->argv[3].p, cmd->argv[3].len, &second)) {
        resp_null_bulk(out);
        return ST_OK;
    }
    double lon1, lat1, lon2, lat2;
    geo_decode((uint64_t)(int64_t)first, &lon1, &lat1);
    geo_decode((uint64_t)(int64_t)second, &lon2, &lat2);
    char text[400];
    int n = snprintf(text, sizeof text, "%.4f", geo_distance(lon1, lat1, lon2, lat2) / unit);
    resp_bulk(out, text, (size_t)n);
    return ST_OK;
}

/* Only the FROMLONLAT ... BYRADIUS ... form, which is all the challenge asks for. */
Status cmd_geosearch(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    bool have_centre = false;
    bool have_radius = false;
    double centre_lon = 0, centre_lat = 0, radius_metres = 0;
    for (int i = 2; i < cmd->argc; i++) {
        if (str_eq_nocase(&cmd->argv[i], "FROMLONLAT")) {
            if (i + 1 >= cmd->argc) {
                return ST_ARGS;
            }
            if (!parse_coordinate(&cmd->argv[i + 1], &centre_lon)) {
                resp_error(out, NOT_A_FLOAT);
                return ST_OK;
            }
            if (i + 2 >= cmd->argc) {
                return ST_ARGS;
            }
            if (!parse_coordinate(&cmd->argv[i + 2], &centre_lat)) {
                resp_error(out, NOT_A_FLOAT);
                return ST_OK;
            }
            have_centre = true;
            i += 2;
        } else if (str_eq_nocase(&cmd->argv[i], "BYRADIUS")) {
            if (i + 1 >= cmd->argc) {
                return ST_ARGS;
            }
            double radius;
            if (!parse_coordinate(&cmd->argv[i + 1], &radius)) {
                resp_error(out, NOT_A_FLOAT);
                return ST_OK;
            }
            if (i + 2 >= cmd->argc) {
                return ST_ARGS;
            }
            double unit = metres_per(&cmd->argv[i + 2]);
            if (unit == 0) {
                resp_error(out, BAD_UNIT);
                return ST_OK;
            }
            radius_metres = radius * unit;
            have_radius = true;
            i += 2;
        }
        // ASC, DESC and friends don't change which members match.
    }
    if (!have_centre || !have_radius) {
        resp_error(out, "ERR syntax error");
        return ST_OK;
    }

    LOOKUP(v, &cmd->argv[1], VT_ZSET);
    size_t found = 0;
    size_t *matches = NULL;
    if (v != NULL) {
        matches = xmalloc((v->zset.len + 1) * sizeof(size_t));
        for (size_t i = 0; i < v->zset.len; i++) {
            double longitude, latitude;
            geo_decode((uint64_t)(int64_t)v->zset.order[i].score, &longitude, &latitude);
            if (geo_distance(centre_lon, centre_lat, longitude, latitude) <= radius_metres) {
                matches[found++] = i;
            }
        }
    }
    resp_array(out, (long long)found);
    for (size_t i = 0; i < found; i++) {
        const ZMember *m = &v->zset.order[matches[i]];
        resp_bulk(out, m->name, m->len);
    }
    free(matches);
    return ST_OK;
}
