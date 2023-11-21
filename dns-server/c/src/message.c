#include "message.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    const unsigned char *packet;
    size_t length;
    size_t position;
} Reader;

static bool read_u8(Reader *in, unsigned *value) {
    if (in->position >= in->length) {
        return false;
    }
    *value = in->packet[in->position++];
    return true;
}

static bool read_u16(Reader *in, uint16_t *value) {
    unsigned high, low;
    if (!read_u8(in, &high) || !read_u8(in, &low)) {
        return false;
    }
    *value = (uint16_t) (high << 8 | low);
    return true;
}

static bool read_u32(Reader *in, uint32_t *value) {
    uint16_t high, low;
    if (!read_u16(in, &high) || !read_u16(in, &low)) {
        return false;
    }
    *value = (uint32_t) high << 16 | low;
    return true;
}

/**
 * A name is a run of labels, each a length byte and that many characters,
 * ending with a zero length. To save space, a name can instead end with a
 * pointer: two bytes starting with binary 11, whose other 14 bits give
 * the offset of the rest of the name earlier in the message.
 */
static bool read_name(Reader *in, Buffer *name) {
    *name = (Buffer) { 0 };
    size_t cursor = in->position;
    bool jumped = false;
    int jumps = 0;
    while (true) {
        if (cursor >= in->length) {
            goto bad; // the name runs past the end of the message
        }
        unsigned label_length = in->packet[cursor];
        if ((label_length & 0xC0) == 0xC0) {
            if (cursor + 1 >= in->length) {
                goto bad;
            }
            if (++jumps > 64) {
                goto bad; // the compression pointers go round in a loop
            }
            size_t target = (label_length & 0x3F) << 8 | in->packet[cursor + 1];
            if (!jumped) {
                in->position = cursor + 2; // reading carries on after the pointer, not after where it points
                jumped = true;
            }
            cursor = target;
            continue;
        }
        if (label_length == 0) {
            if (!jumped) {
                in->position = cursor + 1;
            }
            return true;
        }
        if (cursor + 1 + label_length > in->length) {
            goto bad; // the label runs past the end of the message
        }
        if (name->length > 0) {
            buffer_append_byte(name, '.');
        }
        buffer_append(name, in->packet + cursor + 1, label_length);
        cursor += 1 + label_length;
    }

bad:
    buffer_free(name);
    return false;
}

static bool read_records(Reader *in, unsigned count, Records *records) {
    for (unsigned i = 0; i < count; i++) {
        ResourceRecord record = { 0 };
        uint16_t data_length;
        if (!read_name(in, &record.name)) {
            return false;
        }
        // The last check catches record data that runs past the end of the message.
        if (!read_u16(in, &record.type) || !read_u16(in, &record.record_class) || !read_u32(in, &record.ttl)
                || !read_u16(in, &data_length) || in->position + data_length > in->length) {
            buffer_free(&record.name);
            return false;
        }
        buffer_append(&record.data, in->packet + in->position, data_length);
        in->position += data_length;
        records_add(records, record);
    }
    return true;
}

bool message_parse(const unsigned char *packet, size_t length, Message *message) {
    *message = (Message) { 0 };
    Reader in = { .packet = packet, .length = length, .position = 0 };
    uint16_t id, flags, question_count, answer_count, authority_count, additional_count;
    if (!read_u16(&in, &id) || !read_u16(&in, &flags) || !read_u16(&in, &question_count)
            || !read_u16(&in, &answer_count) || !read_u16(&in, &authority_count)
            || !read_u16(&in, &additional_count)) {
        return false;
    }
    message->header = (Header) {
        .id = id,
        .response = (flags & 0x8000) != 0,
        .opcode = (flags >> 11) & 0xF,
        .authoritative = (flags & 0x0400) != 0,
        .truncated = (flags & 0x0200) != 0,
        .recursion_desired = (flags & 0x0100) != 0,
        .recursion_available = (flags & 0x0080) != 0,
        .response_code = flags & 0xF,
    };

    size_t capacity = 0;
    for (unsigned i = 0; i < question_count; i++) {
        Question question = { 0 };
        if (!read_name(&in, &question.name)) {
            goto bad;
        }
        if (!read_u16(&in, &question.type) || !read_u16(&in, &question.question_class)) {
            buffer_free(&question.name);
            goto bad;
        }
        message->questions = grow(message->questions, message->question_count, &capacity, sizeof *message->questions);
        message->questions[message->question_count++] = question;
    }
    if (read_records(&in, answer_count, &message->answers)
            && read_records(&in, authority_count, &message->authorities)
            && read_records(&in, additional_count, &message->additionals)) {
        return true;
    }

bad:
    message_free(message);
    return false;
}

/**
 * Writes the name as length-prefixed labels. Like the Java version's
 * String.split, dots at the very end are dropped rather than becoming
 * empty labels; any other empty label, or one over 63 bytes, is an error.
 */
static bool write_name(Buffer *out, const Buffer *name, char *error) {
    size_t end = name->length;
    while (end > 0 && name->data[end - 1] == '.') {
        end--;
    }
    size_t start = 0;
    while (start < end) {
        const unsigned char *dot = memchr(name->data + start, '.', end - start);
        size_t label_end = dot == NULL ? end : (size_t) (dot - name->data);
        size_t label_length = label_end - start;
        if (label_length == 0 || label_length > 63) {
            if (error != NULL) {
                snprintf(error, MESSAGE_ERROR_SIZE, "bad label in %.*s", (int) name->length, (const char *) name->data);
            }
            return false;
        }
        buffer_append_byte(out, (unsigned char) label_length);
        buffer_append(out, name->data + start, label_length);
        if (dot == NULL) {
            break;
        }
        start = label_end + 1;
    }
    buffer_append_byte(out, 0); // the root: an empty label ends every name
    return true;
}

bool message_write(const Message *message, Buffer *out, char *error) {
    const Header *header = &message->header;
    buffer_append_u16(out, header->id);
    unsigned flags = (header->response ? 0x8000 : 0)
            | (unsigned) (header->opcode & 0xF) << 11
            | (header->authoritative ? 0x0400 : 0)
            | (header->truncated ? 0x0200 : 0)
            | (header->recursion_desired ? 0x0100 : 0)
            | (header->recursion_available ? 0x0080 : 0)
            | (unsigned) (header->response_code & 0xF);
    buffer_append_u16(out, flags);
    buffer_append_u16(out, (unsigned) message->question_count);
    buffer_append_u16(out, (unsigned) message->answers.count);
    buffer_append_u16(out, (unsigned) message->authorities.count);
    buffer_append_u16(out, (unsigned) message->additionals.count);

    for (size_t i = 0; i < message->question_count; i++) {
        const Question *question = &message->questions[i];
        if (!write_name(out, &question->name, error)) {
            return false;
        }
        buffer_append_u16(out, question->type);
        buffer_append_u16(out, question->question_class);
    }
    const Records *sections[] = { &message->answers, &message->authorities, &message->additionals };
    for (size_t s = 0; s < 3; s++) {
        for (size_t i = 0; i < sections[s]->count; i++) {
            const ResourceRecord *record = &sections[s]->items[i];
            if (!write_name(out, &record->name, error)) {
                return false;
            }
            buffer_append_u16(out, record->type);
            buffer_append_u16(out, record->record_class);
            buffer_append_u16(out, record->ttl >> 16);
            buffer_append_u16(out, record->ttl & 0xFFFF);
            buffer_append_u16(out, (unsigned) record->data.length);
            buffer_append(out, record->data.data, record->data.length);
        }
    }
    return true;
}

void message_free(Message *message) {
    for (size_t i = 0; i < message->question_count; i++) {
        buffer_free(&message->questions[i].name);
    }
    free(message->questions);
    records_free(&message->answers);
    records_free(&message->authorities);
    records_free(&message->additionals);
    *message = (Message) { 0 };
}

void records_add(Records *records, ResourceRecord record) {
    records->items = grow(records->items, records->count, &records->capacity, sizeof *records->items);
    records->items[records->count++] = record;
}

void records_move(Records *to, Records *from) {
    for (size_t i = 0; i < from->count; i++) {
        records_add(to, from->items[i]);
    }
    free(from->items);
    *from = (Records) { 0 };
}

void records_free(Records *records) {
    for (size_t i = 0; i < records->count; i++) {
        buffer_free(&records->items[i].name);
        buffer_free(&records->items[i].data);
    }
    free(records->items);
    *records = (Records) { 0 };
}
