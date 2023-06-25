#include "btree.h"

#include <stdlib.h>
#include <string.h>

#include "records.h"
#include "util.h"

/**
 * Reads a cell's payload into memory the caller frees. A payload too big for
 * its page keeps only its first part here. The rest goes in a chain of
 * overflow pages, each of which starts with the number of the next one.
 */
static unsigned char *read_payload(Database *database, Cursor *cell, int64_t size, bool table_leaf) {
    int64_t usable = database->usable_size;
    int64_t max_local = table_leaf ? usable - 35 : (usable - 12) * 64 / 255 - 23;
    if (size < 0) {
        fail("database disk image is malformed");
    }
    unsigned char *payload = xmalloc((size_t) size);
    if (size <= max_local) {
        memcpy(payload, cursor_take(cell, (size_t) size), (size_t) size);
        return payload;
    }

    // How much stays on the page comes from this formula in the file format docs.
    int64_t min_local = (usable - 12) * 32 / 255 - 23;
    int64_t local = min_local + (size - min_local) % (usable - 4);
    if (local > max_local) {
        local = min_local;
    }

    memcpy(payload, cursor_take(cell, (size_t) local), (size_t) local);
    int64_t filled = local;
    uint32_t overflow_page = cursor_u32(cell);
    while (filled < size) {
        Page *overflow = database_page(database, overflow_page);
        Cursor cursor = cursor_at(overflow->data, overflow->size, 0);
        overflow_page = cursor_u32(&cursor);
        int64_t chunk = size - filled < usable - 4 ? size - filled : usable - 4;
        memcpy(payload + filled, cursor_take(&cursor, (size_t) chunk), (size_t) chunk);
        filled += chunk;
        page_release(overflow);
    }
    return payload;
}

void btree_scan_table(Database *database, uint32_t root_page, RowVisitor visitor, void *context) {
    Page *page = database_page(database, root_page);
    unsigned cells = page_cell_count(page);
    for (unsigned i = 0; i < cells; i++) {
        Cursor cell = page_cell(page, i);
        if (page_is_leaf(page)) {
            int64_t size = cursor_varint(&cell);
            int64_t rowid = cursor_varint(&cell);
            unsigned char *payload = read_payload(database, &cell, size, true);
            visitor(rowid, payload, (size_t) size, context);
            free(payload);
        } else {
            btree_scan_table(database, cursor_u32(&cell), visitor, context);
        }
    }
    if (!page_is_leaf(page)) {
        btree_scan_table(database, page_right_most_pointer(page), visitor, context);
    }
    page_release(page);
}

int64_t btree_count_rows(Database *database, uint32_t root_page) {
    Page *page = database_page(database, root_page);
    if (page_is_leaf(page)) {
        int64_t count = page_cell_count(page);
        page_release(page);
        return count;
    }
    int64_t count = btree_count_rows(database, page_right_most_pointer(page));
    unsigned cells = page_cell_count(page);
    for (unsigned i = 0; i < cells; i++) {
        Cursor cell = page_cell(page, i);
        count += btree_count_rows(database, cursor_u32(&cell));
    }
    page_release(page);
    return count;
}

unsigned char *btree_find_row(Database *database, uint32_t root_page, int64_t rowid, size_t *size) {
    Page *page = database_page(database, root_page);
    while (!page_is_leaf(page)) {
        // The row is under the first cell whose key is at least the rowid,
        // or under the right-most pointer if every key is smaller.
        uint32_t child = page_right_most_pointer(page);
        int low = 0;
        int high = (int) page_cell_count(page) - 1;
        while (low <= high) {
            int middle = low + (high - low) / 2;
            Cursor cell = page_cell(page, (unsigned) middle);
            uint32_t left_child = cursor_u32(&cell);
            if (cursor_varint(&cell) >= rowid) {
                child = left_child;
                high = middle - 1;
            } else {
                low = middle + 1;
            }
        }
        page_release(page);
        page = database_page(database, child);
    }

    unsigned char *payload = NULL;
    int low = 0;
    int high = (int) page_cell_count(page) - 1;
    while (low <= high) {
        int middle = low + (high - low) / 2;
        Cursor cell = page_cell(page, (unsigned) middle);
        int64_t cell_size = cursor_varint(&cell);
        int64_t key = cursor_varint(&cell);
        if (key == rowid) {
            payload = read_payload(database, &cell, cell_size, true);
            *size = (size_t) cell_size;
            break;
        } else if (key < rowid) {
            low = middle + 1;
        } else {
            high = middle - 1;
        }
    }
    page_release(page);
    return payload;
}

void btree_search_index(Database *database, uint32_t root_page, const Value *key, RowidList *rowids) {
    Page *page = database_page(database, root_page);
    bool leaf = page_is_leaf(page);
    unsigned cells = page_cell_count(page);
    for (unsigned i = 0; i < cells; i++) {
        Cursor cell = page_cell(page, i);
        uint32_t left_child = leaf ? 0 : cursor_u32(&cell);
        int64_t size = cursor_varint(&cell);
        unsigned char *payload = read_payload(database, &cell, size, false);
        Record entry = record_decode(payload, (size_t) size, database->text_encoding);
        if (entry.count == 0 || entry.values[entry.count - 1].type != VALUE_INTEGER) {
            fail("database disk image is malformed");
        }
        int comparison = value_compare(&entry.values[0], key);
        int64_t rowid = entry.values[entry.count - 1].integer; // the last column of an index entry is the rowid
        record_free(&entry);
        free(payload);

        if (comparison < 0) {
            continue; // this entry, and everything to its left, is too small
        }
        if (!leaf) {
            btree_search_index(database, left_child, key, rowids);
        }
        if (comparison > 0) {
            page_release(page);
            return; // everything from here on is too big
        }
        rowids->items = grow(rowids->items, rowids->count, &rowids->capacity, sizeof *rowids->items);
        rowids->items[rowids->count++] = rowid;
    }
    if (!leaf) {
        btree_search_index(database, page_right_most_pointer(page), key, rowids);
    }
    page_release(page);
}
