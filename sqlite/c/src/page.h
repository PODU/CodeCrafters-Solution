/*
 * One b-tree page. The page header comes first, then an array of 2-byte
 * pointers to the cells, which live at the far end of the page.
 * Page 1 is special: the 100-byte file header sits in front of its page header.
 */
#ifndef SQLITE_PAGE_H
#define SQLITE_PAGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "cursor.h"

#define PAGE_INTERIOR_INDEX 0x02
#define PAGE_INTERIOR_TABLE 0x05
#define PAGE_LEAF_INDEX 0x0A
#define PAGE_LEAF_TABLE 0x0D

/**
 * Pages come from database_page and go back with page_release. A page is
 * reference-counted, so the cache can drop one that's still being read.
 */
typedef struct {
    uint32_t number;
    unsigned char *data;
    size_t size;
    int references;
} Page;

unsigned page_type(const Page *page);
bool page_is_leaf(const Page *page);
unsigned page_cell_count(const Page *page);

/** Interior pages point at one more child than they have cells: the right-most one. */
uint32_t page_right_most_pointer(const Page *page);

/** Where cell i starts, counted from the start of the page (even on page 1). */
size_t page_cell_offset(const Page *page, unsigned i);

Cursor page_cell(const Page *page, unsigned i);

/** Gives back a page from database_page. */
void page_release(Page *page);

#endif
