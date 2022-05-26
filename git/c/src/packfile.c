#include "packfile.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

enum {
    OBJ_COMMIT = 1,
    OBJ_TREE = 2,
    OBJ_BLOB = 3,
    OBJ_TAG = 4,
    OFS_DELTA = 6, /* the base is given as a distance back in the pack */
    REF_DELTA = 7, /* the base is given by its hash */
};

static const char *const type_names[] = {NULL, "commit", "tree", "blob", "tag"};

typedef struct {
    size_t offset;
    int kind;              /* OBJ_* for a whole object, or one of the deltas */
    size_t base_offset;    /* for an OFS_DELTA */
    char base_hex[41];     /* for a REF_DELTA */
    int resolved;
    char type[8];
    Buf data;              /* the delta until resolved, then the object's content */
    char hex[41];
} PackObject;

typedef struct {
    const unsigned char *pack;
    size_t len;
    size_t position;
} PackReader;

static unsigned char next_byte(PackReader *r) {
    if (r->position >= r->len) die("pack ended in the middle of an object");
    return r->pack[r->position++];
}

/* Inflates the zlib stream at the current position, and moves past exactly the bytes it used. */
static void inflate_object(PackReader *r, size_t expected_size, Buf *out) {
    z_stream stream;
    memset(&stream, 0, sizeof stream);
    if (inflateInit(&stream) != Z_OK) die("zlib failed to start");
    out->cap = expected_size + 1; /* one spare byte, to notice an object bigger than its header says */
    out->data = xmalloc(out->cap);
    stream.next_in = (unsigned char *)r->pack + r->position;
    stream.avail_in = (uInt)(r->len - r->position);
    stream.next_out = out->data;
    stream.avail_out = (uInt)out->cap;
    int status;
    do {
        status = inflate(&stream, Z_NO_FLUSH);
        if (status != Z_OK && status != Z_STREAM_END) die("corrupt object in pack");
        if (status == Z_OK && stream.avail_out == 0) die("pack object is bigger than its header says");
        if (status == Z_OK && stream.avail_in == 0) die("pack ended in the middle of an object");
    } while (status != Z_STREAM_END);
    if (stream.total_out != expected_size) {
        die("pack object is %lu bytes, expected %lu", (unsigned long)stream.total_out, (unsigned long)expected_size);
    }
    out->len = stream.total_out;
    out->data[out->len] = '\0';
    r->position += stream.total_in;
    inflateEnd(&stream);
}

/*
 * The OFS_DELTA distance has its own varint flavour: each continuation adds
 * one before shifting, so that no two encodings mean the same number.
 */
static size_t read_offset_distance(PackReader *r) {
    unsigned char b = next_byte(r);
    size_t distance = b & 0x7F;
    while (b & 0x80) {
        b = next_byte(r);
        distance = ((distance + 1) << 7) | (b & 0x7F);
    }
    return distance;
}

/* Resolved objects by hash: open addressing over indices into the object array. */
typedef struct {
    size_t *slots; /* index + 1, so 0 means empty */
    size_t mask;
} HashIndex;

static size_t hash_slot(const char *hex, size_t mask) {
    size_t h = 0;
    for (int i = 0; i < 16; i++) h = h * 16 + (size_t)(hex[i] <= '9' ? hex[i] - '0' : hex[i] - 'a' + 10);
    return h & mask;
}

static void hash_index_put(HashIndex *index, const PackObject *objects, size_t i) {
    size_t slot = hash_slot(objects[i].hex, index->mask);
    while (index->slots[slot] && strcmp(objects[index->slots[slot] - 1].hex, objects[i].hex) != 0) {
        slot = (slot + 1) & index->mask;
    }
    index->slots[slot] = i + 1;
}

static PackObject *hash_index_get(const HashIndex *index, PackObject *objects, const char *hex) {
    size_t slot = hash_slot(hex, index->mask);
    while (index->slots[slot]) {
        PackObject *object = &objects[index->slots[slot] - 1];
        if (strcmp(object->hex, hex) == 0) return object;
        slot = (slot + 1) & index->mask;
    }
    return NULL;
}

/* Objects come in offset order, so an offset is found by binary search. */
static PackObject *find_by_offset(PackObject *objects, size_t count, size_t offset) {
    size_t low = 0, high = count;
    while (low < high) {
        size_t mid = low + (high - low) / 2;
        if (objects[mid].offset == offset) return &objects[mid];
        if (objects[mid].offset < offset) low = mid + 1;
        else high = mid;
    }
    return NULL;
}

static void store(const Repository *repo, HashIndex *index, PackObject *objects, size_t i) {
    PackObject *object = &objects[i];
    repo_write(repo, object->type, object->data.data, object->data.len, object->hex);
    object->resolved = 1;
    hash_index_put(index, objects, i);
}

size_t pack_unpack(const unsigned char *pack, size_t len, const Repository *repo) {
    if (len < 12 || memcmp(pack, "PACK", 4) != 0) die("server didn't send a packfile");
    size_t count = (size_t)pack[8] << 24 | (size_t)pack[9] << 16 | (size_t)pack[10] << 8 | pack[11];

    PackObject *objects = calloc(count ? count : 1, sizeof *objects);
    if (!objects) die("out of memory");
    HashIndex index;
    index.mask = 1;
    while (index.mask < count * 2) index.mask <<= 1;
    index.slots = calloc(index.mask, sizeof *index.slots);
    if (!index.slots) die("out of memory");
    index.mask -= 1;

    PackReader reader = {pack, len, 12};
    for (size_t i = 0; i < count; i++) {
        PackObject *object = &objects[i];
        object->offset = reader.position;
        /* The type, and a size varint whose first 4 bits share a byte with the type. */
        unsigned char b = next_byte(&reader);
        object->kind = (b >> 4) & 0x07;
        size_t size = b & 0x0F;
        for (int shift = 4; b & 0x80; shift += 7) {
            b = next_byte(&reader);
            size |= (size_t)(b & 0x7F) << shift;
        }

        if (object->kind == OFS_DELTA) {
            size_t distance = read_offset_distance(&reader);
            if (distance > object->offset) die("delta base is before the start of the pack");
            object->base_offset = object->offset - distance;
        } else if (object->kind == REF_DELTA) {
            if (reader.position + 20 > len) die("pack ended in the middle of an object");
            to_hex(pack + reader.position, object->base_hex);
            reader.position += 20;
        } else if (object->kind >= OBJ_COMMIT && object->kind <= OBJ_TAG) {
            strcpy(object->type, type_names[object->kind]);
        } else {
            die("unknown object type %d in pack", object->kind);
        }
        inflate_object(&reader, size, &object->data);
        if (object->type[0]) store(repo, &index, objects, i);
    }

    /* A delta's base may itself be a delta, so keep going until nothing more can be resolved. */
    size_t waiting;
    do {
        waiting = 0;
        size_t progress = 0;
        for (size_t i = 0; i < count; i++) {
            PackObject *object = &objects[i];
            if (object->resolved) continue;
            PackObject *base = object->kind == OFS_DELTA ? find_by_offset(objects, count, object->base_offset)
                                                         : hash_index_get(&index, objects, object->base_hex);
            GitObject from_repo;
            int have_repo_base = 0;
            if (base && !base->resolved) base = NULL;
            if (!base && object->kind == REF_DELTA) have_repo_base = repo_read(repo, object->base_hex, &from_repo) == 0;
            if (!base && !have_repo_base) {
                waiting++;
                continue;
            }

            Buf result = BUF_INIT;
            apply_delta(base ? &base->data : &from_repo.content, &object->data, &result);
            strcpy(object->type, base ? base->type : from_repo.type);
            if (have_repo_base) buf_free(&from_repo.content);
            buf_free(&object->data);
            object->data = result;
            store(repo, &index, objects, i);
            progress++;
        }
        if (waiting && !progress) die("%lu delta(s) in the pack have no base object", (unsigned long)waiting);
    } while (waiting);

    for (size_t i = 0; i < count; i++) buf_free(&objects[i].data);
    free(objects);
    free(index.slots);
    return count;
}

/* A plain little-endian varint, as used for the two sizes at the start of a delta. */
static size_t read_delta_size(const Buf *delta, size_t *i) {
    size_t value = 0;
    int shift = 0;
    unsigned char b;
    do {
        if (*i >= delta->len) die("delta is truncated");
        b = delta->data[(*i)++];
        value |= (size_t)(b & 0x7F) << shift;
        shift += 7;
    } while (b & 0x80);
    return value;
}

/*
 * A delta starts with the base's size and the result's size, then a list of
 * instructions: copy a range out of the base, or insert new bytes taken from the delta itself.
 */
void apply_delta(const Buf *base, const Buf *delta, Buf *result) {
    size_t i = 0;
    size_t base_size = read_delta_size(delta, &i);
    size_t result_size = read_delta_size(delta, &i);
    if (base_size != base->len) {
        die("delta expects a base of %lu bytes, got %lu", (unsigned long)base_size, (unsigned long)base->len);
    }

    while (i < delta->len) {
        unsigned char instruction = delta->data[i++];
        if (instruction & 0x80) {
            /* Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes. */
            size_t offset = 0, size = 0;
            for (int bit = 0; bit < 7; bit++) {
                if (!(instruction & (1 << bit))) continue;
                if (i >= delta->len) die("delta is truncated");
                size_t value = delta->data[i++];
                if (bit < 4) offset |= value << (8 * bit);
                else size |= value << (8 * (bit - 4));
            }
            if (size == 0) size = 0x10000; /* zero means 64 KiB, the one size that doesn't fit in the bits */
            if (offset + size > base->len) die("delta copies from outside its base");
            buf_append(result, base->data + offset, size);
        } else if (instruction != 0) {
            /* Insert the next `instruction` bytes of the delta as they are. */
            if (i + instruction > delta->len) die("delta is truncated");
            buf_append(result, delta->data + i, instruction);
            i += instruction;
        } else {
            die("delta contains a reserved zero instruction");
        }
    }
    if (result->len != result_size) {
        die("delta produced %lu bytes, expected %lu", (unsigned long)result->len, (unsigned long)result_size);
    }
    if (!result->data) buf_append(result, "", 0); /* an empty object still gets a valid buffer */
}
