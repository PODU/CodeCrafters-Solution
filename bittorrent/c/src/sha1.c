#include "sha1.h"

#include <stdint.h>
#include <string.h>

static uint32_t rotate_left(uint32_t value, int bits) {
    return (value << bits) | (value >> (32 - bits));
}

/** Mixes one 64-byte block into the running state. */
static void process_block(uint32_t state[5], const unsigned char block[64]) {
    uint32_t w[80];
    for (int i = 0; i < 16; i++) {
        w[i] = ((uint32_t) block[4 * i] << 24) | ((uint32_t) block[4 * i + 1] << 16)
             | ((uint32_t) block[4 * i + 2] << 8) | (uint32_t) block[4 * i + 3];
    }
    for (int i = 16; i < 80; i++) {
        w[i] = rotate_left(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }

    uint32_t a = state[0], b = state[1], c = state[2], d = state[3], e = state[4];
    for (int i = 0; i < 80; i++) {
        uint32_t f, k;
        if (i < 20) {
            f = (b & c) | (~b & d);
            k = 0x5A827999;
        } else if (i < 40) {
            f = b ^ c ^ d;
            k = 0x6ED9EBA1;
        } else if (i < 60) {
            f = (b & c) | (b & d) | (c & d);
            k = 0x8F1BBCDC;
        } else {
            f = b ^ c ^ d;
            k = 0xCA62C1D6;
        }
        uint32_t temp = rotate_left(a, 5) + f + e + k + w[i];
        e = d;
        d = c;
        c = rotate_left(b, 30);
        b = a;
        a = temp;
    }
    state[0] += a;
    state[1] += b;
    state[2] += c;
    state[3] += d;
    state[4] += e;
}

void sha1(const void *data, size_t length, unsigned char digest[SHA1_LENGTH]) {
    uint32_t state[5] = { 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0 };
    const unsigned char *bytes = data;

    size_t whole_blocks = length / 64;
    for (size_t i = 0; i < whole_blocks; i++) {
        process_block(state, bytes + 64 * i);
    }

    // Padding: a 1 bit, zeros, then the message length in bits as a 64-bit big-endian number.
    unsigned char tail[128] = { 0 };
    size_t rest = length - 64 * whole_blocks;
    memcpy(tail, bytes + 64 * whole_blocks, rest);
    tail[rest] = 0x80;
    size_t tail_length = rest + 1 + 8 <= 64 ? 64 : 128;
    uint64_t bits = (uint64_t) length * 8;
    for (int i = 0; i < 8; i++) {
        tail[tail_length - 1 - i] = (unsigned char) (bits >> (8 * i));
    }
    for (size_t offset = 0; offset < tail_length; offset += 64) {
        process_block(state, tail + offset);
    }

    for (int i = 0; i < 5; i++) {
        digest[4 * i] = (unsigned char) (state[i] >> 24);
        digest[4 * i + 1] = (unsigned char) (state[i] >> 16);
        digest[4 * i + 2] = (unsigned char) (state[i] >> 8);
        digest[4 * i + 3] = (unsigned char) state[i];
    }
}
