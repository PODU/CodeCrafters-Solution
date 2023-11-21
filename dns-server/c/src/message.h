/*
 * A DNS message: a 12-byte header, then the question, answer, authority and
 * additional sections. The wire format is in RFC 1035, section 4.1.
 */
#ifndef DNS_SERVER_MESSAGE_H
#define DNS_SERVER_MESSAGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "util.h"

#define TYPE_A 1
#define CLASS_IN 1

/** Room for message_write's error, which names the offending name. */
#define MESSAGE_ERROR_SIZE 512

/** Only the flags. The section counts come from the arrays when the message is written. */
typedef struct {
    uint16_t id;
    bool response;
    int opcode;
    bool authoritative;
    bool truncated;
    bool recursion_desired;
    bool recursion_available;
    int response_code;
} Header;

/** A name is its labels joined with dots, kept as bytes since labels can hold any byte. */
typedef struct {
    Buffer name;
    uint16_t type;
    uint16_t question_class;
} Question;

/** A resource record. data is kept as raw bytes: for an A record, the four bytes of the address. */
typedef struct {
    Buffer name;
    uint16_t type;
    uint16_t record_class;
    uint32_t ttl;
    Buffer data;
} ResourceRecord;

typedef struct {
    ResourceRecord *items;
    size_t count;
    size_t capacity;
} Records;

/**
 * A parsed message owns everything it points to, and is freed with
 * message_free. A message built only to be written can borrow its parts.
 */
typedef struct {
    Header header;
    Question *questions;
    size_t question_count;
    Records answers;
    Records authorities;
    Records additionals;
} Message;

/** Parses packet[0..length). Returns false if it isn't a well-formed message. */
bool message_parse(const unsigned char *packet, size_t length, Message *message);

/**
 * Appends the message to out, without compressing names. The tester doesn't
 * need it, and the answers stay small. Returns false, with a reason in
 * error[0..MESSAGE_ERROR_SIZE) unless error is NULL, if a name can't be written.
 */
bool message_write(const Message *message, Buffer *out, char *error);

void message_free(Message *message);

/** Adds a record to the end of the list, which takes ownership of it. */
void records_add(Records *records, ResourceRecord record);

/** Moves every record in from onto the end of to, leaving from empty. */
void records_move(Records *to, Records *from);

void records_free(Records *records);

#endif
