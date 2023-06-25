#include "page.h"

#include <stdlib.h>

static size_t header(const Page *page) {
    return page->number == 1 ? 100 : 0;
}

static Cursor at(const Page *page, size_t position) {
    return cursor_at(page->data, page->size, position);
}

unsigned page_type(const Page *page) {
    Cursor cursor = at(page, header(page));
    return cursor_u8(&cursor);
}

bool page_is_leaf(const Page *page) {
    unsigned type = page_type(page);
    return type == PAGE_LEAF_TABLE || type == PAGE_LEAF_INDEX;
}

unsigned page_cell_count(const Page *page) {
    Cursor cursor = at(page, header(page) + 3);
    return cursor_u16(&cursor);
}

uint32_t page_right_most_pointer(const Page *page) {
    Cursor cursor = at(page, header(page) + 8);
    return cursor_u32(&cursor);
}

size_t page_cell_offset(const Page *page, unsigned i) {
    size_t header_size = page_is_leaf(page) ? 8 : 12;
    Cursor cursor = at(page, header(page) + header_size + 2 * (size_t) i);
    return cursor_u16(&cursor);
}

Cursor page_cell(const Page *page, unsigned i) {
    return at(page, page_cell_offset(page, i));
}

void page_release(Page *page) {
    if (--page->references == 0) {
        free(page->data);
        free(page);
    }
}
