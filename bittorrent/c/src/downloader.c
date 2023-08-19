#define _POSIX_C_SOURCE 200809L

#include "downloader.h"

#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <time.h>

#include "peer.h"
#include "util.h"

#define MAX_PEERS 5
#define POLL_TIMEOUT_MS 200

/*
 * The pieces still to fetch. Workers take from the front, and failed pieces
 * go back on the front. The array is kept back to front, so the front is its
 * last element. It never holds more than it started with, since only pieces
 * that were taken out get put back.
 */
typedef struct {
    pthread_mutex_t mutex;
    pthread_cond_t ready;
    int *pieces;
    size_t count;
} PieceQueue;

static void queue_init(PieceQueue *queue, const int *pieces, size_t count) {
    pthread_mutex_init(&queue->mutex, NULL);
    pthread_cond_init(&queue->ready, NULL);
    queue->pieces = xmalloc(count * sizeof *queue->pieces);
    queue->count = count;
    for (size_t i = 0; i < count; i++) {
        queue->pieces[i] = pieces[count - 1 - i];
    }
}

static void queue_destroy(PieceQueue *queue) {
    pthread_mutex_destroy(&queue->mutex);
    pthread_cond_destroy(&queue->ready);
    free(queue->pieces);
}

/** Waits up to timeout_ms for a piece. Returns false if none turned up. */
static bool queue_poll(PieceQueue *queue, int *index, int timeout_ms) {
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += timeout_ms / 1000;
    deadline.tv_nsec += (long) (timeout_ms % 1000) * 1000000L;
    if (deadline.tv_nsec >= 1000000000L) {
        deadline.tv_sec++;
        deadline.tv_nsec -= 1000000000L;
    }

    pthread_mutex_lock(&queue->mutex);
    while (queue->count == 0) {
        if (pthread_cond_timedwait(&queue->ready, &queue->mutex, &deadline) == ETIMEDOUT) {
            break;
        }
    }
    bool found = queue->count > 0;
    if (found) {
        *index = queue->pieces[--queue->count];
    }
    pthread_mutex_unlock(&queue->mutex);
    return found;
}

static void queue_push_front(PieceQueue *queue, int index) {
    pthread_mutex_lock(&queue->mutex);
    queue->pieces[queue->count++] = index;
    pthread_mutex_unlock(&queue->mutex);
    pthread_cond_signal(&queue->ready);
}

/* What the workers share. */
typedef struct {
    const Torrent *torrent;
    bool with_extensions;
    long long offset_override; /* 0 puts everything at the start, -1 puts each piece at its place in the file */
    PieceQueue queue;
    atomic_int remaining;
    FILE *file;
    pthread_mutex_t file_mutex; /* each write seeks to its own offset, so they take turns */
} Download;

typedef struct {
    Download *download;
    const PeerAddress *peer;
} Worker;

static bool write_at(Download *download, long long offset, const unsigned char *data, size_t length) {
    pthread_mutex_lock(&download->file_mutex);
    bool ok = fseeko(download->file, (off_t) offset, SEEK_SET) == 0
            && fwrite(data, 1, length, download->file) == length
            && fflush(download->file) == 0;
    pthread_mutex_unlock(&download->file_mutex);
    if (!ok) {
        set_error("couldn't write to the output file");
    }
    return ok;
}

static void *work(void *argument) {
    Worker *worker = argument;
    Download *download = worker->download;
    const Torrent *torrent = download->torrent;

    PeerConnection *connection = peer_open(worker->peer->host, worker->peer->port, torrent->info_hash,
                                           download->with_extensions);
    bool failed = connection == NULL;
    while (!failed && atomic_load(&download->remaining) > 0) {
        // Poll rather than wait forever, so we notice when other workers have finished everything.
        int index;
        if (!queue_poll(&download->queue, &index, POLL_TIMEOUT_MS)) {
            continue;
        }
        unsigned char *piece = peer_download_piece(connection, index, torrent_piece_size(torrent, (size_t) index),
                                                   torrent_piece_hash(torrent, (size_t) index));
        long long offset = download->offset_override >= 0
                ? download->offset_override : (long long) index * torrent->piece_length;
        if (piece == NULL
                || !write_at(download, offset, piece, (size_t) torrent_piece_size(torrent, (size_t) index))) {
            queue_push_front(&download->queue, index); // someone else can have a go
            failed = true;
        } else {
            atomic_fetch_sub(&download->remaining, 1);
        }
        free(piece);
    }
    if (failed) {
        fprintf(stderr, "Giving up on peer %s:%d: %s\n", worker->peer->host, worker->peer->port, last_error());
    }
    peer_close(connection);
    return NULL;
}

static bool download(const Torrent *torrent, const PeerList *peers, bool with_extensions,
                     const int *pieces, size_t piece_count, const char *output, long long offset_override) {
    if (peers->count == 0) {
        set_error("the tracker didn't give us any peers");
        return false;
    }

    Download shared = {
        .torrent = torrent,
        .with_extensions = with_extensions,
        .offset_override = offset_override,
    };
    shared.file = fopen(output, "wb");
    if (shared.file == NULL) {
        set_error("can't open %s for writing", output);
        return false;
    }
    pthread_mutex_init(&shared.file_mutex, NULL);
    queue_init(&shared.queue, pieces, piece_count);
    atomic_init(&shared.remaining, (int) piece_count);

    size_t worker_count = peers->count < MAX_PEERS ? peers->count : MAX_PEERS;
    Worker workers[MAX_PEERS];
    pthread_t threads[MAX_PEERS];
    bool started[MAX_PEERS] = { false };
    for (size_t i = 0; i < worker_count; i++) {
        workers[i] = (Worker) { &shared, &peers->items[i] };
        started[i] = pthread_create(&threads[i], NULL, work, &workers[i]) == 0;
    }
    for (size_t i = 0; i < worker_count; i++) {
        if (started[i]) {
            pthread_join(threads[i], NULL);
        }
    }

    int remaining = atomic_load(&shared.remaining);
    bool closed = fclose(shared.file) == 0;
    pthread_mutex_destroy(&shared.file_mutex);
    queue_destroy(&shared.queue);
    if (remaining > 0) {
        set_error("every peer failed with %d piece(s) still missing", remaining);
        return false;
    }
    if (!closed) {
        set_error("couldn't write to the output file");
        return false;
    }
    return true;
}

bool download_piece(const Torrent *torrent, const PeerList *peers, bool with_extensions,
                    int index, const char *output) {
    if (index < 0 || (size_t) index >= torrent->piece_count) {
        set_error("there's no piece %d, the torrent has %zu", index, torrent->piece_count);
        return false;
    }
    return download(torrent, peers, with_extensions, &index, 1, output, 0);
}

bool download_all(const Torrent *torrent, const PeerList *peers, bool with_extensions, const char *output) {
    int *all = xmalloc(torrent->piece_count * sizeof *all);
    for (size_t i = 0; i < torrent->piece_count; i++) {
        all[i] = (int) i;
    }
    bool ok = download(torrent, peers, with_extensions, all, torrent->piece_count, output, -1);
    free(all);
    return ok;
}
