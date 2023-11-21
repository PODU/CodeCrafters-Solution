#define _GNU_SOURCE
#include "server.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/* Handed out when there's no upstream server, or it had nothing for us. */
static const unsigned char PLACEHOLDER_ADDRESS[] = { 8, 8, 8, 8 };
#define PLACEHOLDER_TTL 60
#define NOT_IMPLEMENTED 4
#define FORMAT_ERROR 1

/** One packet to answer, and where to send the answer. */
typedef struct {
    const Forwarder *forwarder;
    int fd;
    unsigned char *bytes;
    size_t length;
    struct sockaddr_in client;
} Request;

/** One question being answered, possibly on a thread of its own. */
typedef struct {
    const Forwarder *forwarder;
    const Question *question;
    bool recursion_desired;
    Records answers;
    bool ok;
    pthread_t thread;
    bool threaded;
} Lookup;

static void answers_for(Lookup *lookup) {
    if (lookup->forwarder != NULL) {
        lookup->ok = forwarder_resolve(lookup->forwarder, lookup->question, lookup->recursion_desired,
                                       &lookup->answers);
        if (!lookup->ok || lookup->answers.count > 0) {
            return;
        }
    } else {
        lookup->answers = (Records) { 0 };
        lookup->ok = true;
    }
    // Nobody to ask, or they didn't know: answer A questions with a fixed address.
    const Question *question = lookup->question;
    if (question->type == TYPE_A && question->question_class == CLASS_IN) {
        ResourceRecord record = {
            .name = buffer_copy(&question->name),
            .type = TYPE_A,
            .record_class = CLASS_IN,
            .ttl = PLACEHOLDER_TTL,
        };
        buffer_append(&record.data, PLACEHOLDER_ADDRESS, sizeof PLACEHOLDER_ADDRESS);
        records_add(&lookup->answers, record);
    }
}

static void *lookup_thread(void *argument) {
    answers_for(argument);
    return NULL;
}

static bool write_reply(uint16_t id, int opcode, bool recursion_desired, int response_code,
                        const Message *query, const Records *answers, Buffer *reply, char *error) {
    Message message = {
        .header = {
            .id = id,
            .response = true,
            .opcode = opcode,
            .recursion_desired = recursion_desired,
            .response_code = response_code,
        },
    };
    // Borrowed from the query and the lookups, so the reply itself is never freed.
    if (query != NULL) {
        message.questions = query->questions;
        message.question_count = query->question_count;
    }
    if (answers != NULL) {
        message.answers = *answers;
    }
    return message_write(&message, reply, error);
}

static bool answer_questions(const Forwarder *forwarder, const Message *query, Buffer *reply, char *error) {
    // Ask about every question at once, so that several questions take no
    // longer than one. The answers still go out in question order.
    Lookup *lookups = xmalloc(query->question_count * sizeof *lookups);
    for (size_t i = 0; i < query->question_count; i++) {
        lookups[i] = (Lookup) {
            .forwarder = forwarder,
            .question = &query->questions[i],
            .recursion_desired = query->header.recursion_desired,
        };
        // Without a forwarder the answer is instant, so there's nothing to wait for in parallel.
        // If a thread can't be started, asking from this one is slower but still right.
        if (forwarder != NULL && pthread_create(&lookups[i].thread, NULL, lookup_thread, &lookups[i]) == 0) {
            lookups[i].threaded = true;
        } else {
            answers_for(&lookups[i]);
        }
    }
    bool ok = true;
    Records answers = { 0 };
    for (size_t i = 0; i < query->question_count; i++) {
        if (lookups[i].threaded) {
            pthread_join(lookups[i].thread, NULL);
        }
        ok = ok && lookups[i].ok;
        records_move(&answers, &lookups[i].answers);
    }
    free(lookups);

    if (ok) {
        ok = write_reply(query->header.id, 0, query->header.recursion_desired, 0, query, &answers, reply, error);
    } else {
        snprintf(error, MESSAGE_ERROR_SIZE, "couldn't resolve a question");
    }
    records_free(&answers);
    return ok;
}

/**
 * Builds the reply to one request in reply, which stays empty when the
 * request is too broken to reply to. Returns false, with the reason in
 * error[0..MESSAGE_ERROR_SIZE), if the reply couldn't be built.
 */
static bool answer(const Forwarder *forwarder, const unsigned char *request, size_t length,
                   Buffer *reply, char *error) {
    Message query;
    if (!message_parse(request, length, &query)) {
        // We can still say "format error", as long as there's an ID to reply to.
        if (length < 2) {
            return true;
        }
        uint16_t id = (uint16_t) (request[0] << 8 | request[1]);
        return write_reply(id, 0, false, FORMAT_ERROR, NULL, NULL, reply, error);
    }

    bool ok = true;
    const Header *header = &query.header;
    if (header->response) {
        // Someone sent us a reply; answering it could start an endless back-and-forth.
    } else if (header->opcode != 0) {
        // Only standard queries (opcode 0) are supported.
        ok = write_reply(header->id, header->opcode, header->recursion_desired, NOT_IMPLEMENTED, &query, NULL,
                         reply, error);
    } else {
        ok = answer_questions(forwarder, &query, reply, error);
    }
    message_free(&query);
    return ok;
}

static void *respond_thread(void *argument) {
    Request *request = argument;
    Buffer reply = { 0 };
    char error[MESSAGE_ERROR_SIZE];
    bool ok = answer(request->forwarder, request->bytes, request->length, &reply, error);
    if (ok && reply.length > 0
            && sendto(request->fd, reply.data, reply.length, 0, (const struct sockaddr *) &request->client,
                      sizeof request->client) < 0) {
        snprintf(error, sizeof error, "%s", strerror(errno));
        ok = false;
    }
    if (!ok) {
        char client[INET_ADDRSTRLEN];
        inet_ntop(AF_INET, &request->client.sin_addr, client, sizeof client);
        fprintf(stderr, "Couldn't answer /%s:%d: %s\n", client, ntohs(request->client.sin_port), error);
    }
    buffer_free(&reply);
    free(request->bytes);
    free(request);
    return NULL;
}

void server_serve(const Forwarder *forwarder, int port) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        return;
    }
    struct sockaddr_in address = {
        .sin_family = AF_INET,
        .sin_port = htons((uint16_t) port),
        .sin_addr = { .s_addr = htonl(INADDR_ANY) },
    };
    if (bind(fd, (struct sockaddr *) &address, sizeof address) != 0) {
        int error = errno;
        close(fd);
        errno = error;
        return;
    }
    printf("Listening on UDP port %d\n", port);

    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    // Nobody joins request threads, so let each one clean up after itself when it ends.
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    while (true) {
        unsigned char buffer[4096];
        struct sockaddr_in client;
        socklen_t client_length = sizeof client;
        ssize_t length = recvfrom(fd, buffer, sizeof buffer, 0, (struct sockaddr *) &client, &client_length);
        if (length < 0) {
            if (errno == EINTR) {
                continue;
            }
            int error = errno;
            pthread_attr_destroy(&attributes);
            close(fd);
            errno = error;
            return;
        }
        Request *request = xmalloc(sizeof *request);
        request->forwarder = forwarder;
        request->fd = fd;
        request->bytes = xmalloc((size_t) length);
        memcpy(request->bytes, buffer, (size_t) length);
        request->length = (size_t) length;
        request->client = client;
        // Forwarding can take a while, so don't make other clients wait behind it.
        pthread_t thread;
        int error = pthread_create(&thread, &attributes, respond_thread, request);
        if (error != 0) {
            fprintf(stderr, "Couldn't start a thread for a request: %s\n", strerror(error));
            free(request->bytes);
            free(request);
        }
    }
}
