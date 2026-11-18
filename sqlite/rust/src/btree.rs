//! Walks the b-trees that hold tables and indexes.
//!
//! Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
//! cells hold a child page plus the largest rowid in that child. Index entries
//! live in interior cells as well as leaves, so a search has to look at both.
//! A WITHOUT ROWID table is stored as an index b-tree, keyed by its primary key.

use std::cmp::Ordering;
use std::rc::Rc;

use crate::cursor::Cursor;
use crate::database::Database;
use crate::page::Page;
use crate::values::{self, Value};
use crate::{Error, Result, records};

/// Called with each row's rowid and its payload, still in the record format.
pub type RowVisitor<'v> = dyn FnMut(i64, &[u8]) -> Result<()> + 'v;

/// SQLite's own b-trees are never deeper than 20 levels. A deeper one means
/// the pages point round in a loop.
const MAX_DEPTH: usize = 40;

pub struct BTree<'a> {
    database: &'a Database,
}

impl<'a> BTree<'a> {
    pub fn new(database: &'a Database) -> Self {
        BTree { database }
    }

    /// A page that has to be part of a b-tree, at most MAX_DEPTH levels down.
    fn page(&self, number: u32, depth: usize) -> Result<Rc<Page>> {
        if depth > MAX_DEPTH {
            return Err(Error::new("database disk image is malformed (b-tree too deep)"));
        }
        let page = self.database.page(number)?;
        page.check_btree(number)?;
        Ok(page)
    }

    /// Visits every row of a table, in rowid order.
    pub fn scan_table(&self, root_page: u32, visitor: &mut RowVisitor) -> Result<()> {
        self.scan_table_at(root_page, 0, visitor)
    }

    fn scan_table_at(&self, page_number: u32, depth: usize, visitor: &mut RowVisitor) -> Result<()> {
        let page = self.page(page_number, depth)?;
        if page.is_index() {
            return Err(Error::new("database disk image is malformed (index page in a table b-tree)"));
        }
        for i in 0..page.cell_count()? {
            let mut cell = page.cell(i)?;
            if page.is_leaf() {
                let size = cell.varint()?;
                let rowid = cell.varint()?;
                visitor(rowid, &self.read_payload(&mut cell, size, true)?)?;
            } else {
                self.scan_table_at(cell.u32()?, depth + 1, visitor)?;
            }
        }
        if !page.is_leaf() {
            self.scan_table_at(page.right_most_pointer()?, depth + 1, visitor)?;
        }
        Ok(())
    }

    /// Visits every entry of an index b-tree in order, which for a WITHOUT
    /// ROWID table means every row in primary key order. There's no rowid, so
    /// the visitor gets 0.
    pub fn scan_index(&self, root_page: u32, visitor: &mut RowVisitor) -> Result<()> {
        self.scan_index_at(root_page, 0, visitor)
    }

    fn scan_index_at(&self, page_number: u32, depth: usize, visitor: &mut RowVisitor) -> Result<()> {
        let page = self.page(page_number, depth)?;
        if !page.is_index() {
            return Err(Error::new("database disk image is malformed (table page in an index b-tree)"));
        }
        for i in 0..page.cell_count()? {
            let mut cell = page.cell(i)?;
            // An interior cell's own entry comes after everything in its left child.
            if !page.is_leaf() {
                self.scan_index_at(cell.u32()?, depth + 1, visitor)?;
            }
            let size = cell.varint()?;
            visitor(0, &self.read_payload(&mut cell, size, false)?)?;
        }
        if !page.is_leaf() {
            self.scan_index_at(page.right_most_pointer()?, depth + 1, visitor)?;
        }
        Ok(())
    }

    /// Counts rows (or index entries) without decoding any of them.
    pub fn count_rows(&self, root_page: u32) -> Result<u64> {
        self.count_rows_at(root_page, 0)
    }

    fn count_rows_at(&self, page_number: u32, depth: usize) -> Result<u64> {
        let page = self.page(page_number, depth)?;
        let cells = page.cell_count()?;
        if page.is_leaf() {
            return Ok(cells as u64);
        }
        // In an index b-tree, every interior cell holds an entry too.
        let mut count = if page.is_index() { cells as u64 } else { 0 };
        count += self.count_rows_at(page.right_most_pointer()?, depth + 1)?;
        for i in 0..cells {
            count += self.count_rows_at(page.cell(i)?.u32()?, depth + 1)?;
        }
        Ok(count)
    }

    /// Finds one row by rowid, or returns `None` if there's no such row.
    pub fn find_row(&self, root_page: u32, rowid: i64) -> Result<Option<Vec<u8>>> {
        let mut depth = 0;
        let mut page = self.page(root_page, depth)?;
        while !page.is_leaf() {
            // The row is under the first cell whose key is at least the rowid,
            // or under the right-most pointer if every key is smaller.
            let mut child = page.right_most_pointer()?;
            let (mut low, mut high) = (0, page.cell_count()?);
            while low < high {
                let middle = (low + high) / 2;
                let mut cell = page.cell(middle)?;
                let left_child = cell.u32()?;
                if cell.varint()? >= rowid {
                    child = left_child;
                    high = middle;
                } else {
                    low = middle + 1;
                }
            }
            depth += 1;
            page = self.page(child, depth)?;
        }

        let (mut low, mut high) = (0, page.cell_count()?);
        while low < high {
            let middle = (low + high) / 2;
            let mut cell = page.cell(middle)?;
            let size = cell.varint()?;
            match cell.varint()?.cmp(&rowid) {
                Ordering::Equal => return self.read_payload(&mut cell, size, true).map(Some),
                Ordering::Less => low = middle + 1,
                Ordering::Greater => high = middle,
            }
        }
        Ok(None)
    }

    /// Collects the rowid of every index entry whose first column equals key.
    /// Entries are sorted, so whole subtrees that are all too small or all too
    /// big get skipped without being read.
    pub fn search_index(&self, root_page: u32, key: &Value, rowids: &mut Vec<i64>) -> Result<()> {
        self.search_index_at(root_page, 0, key, rowids)
    }

    fn search_index_at(&self, page_number: u32, depth: usize, key: &Value, rowids: &mut Vec<i64>) -> Result<()> {
        let page = self.page(page_number, depth)?;
        for i in 0..page.cell_count()? {
            let mut cell = page.cell(i)?;
            let left_child = if page.is_leaf() { 0 } else { cell.u32()? };
            let size = cell.varint()?;
            let entry = records::decode(&self.read_payload(&mut cell, size, false)?, self.database.text_encoding)?;
            let comparison = values::compare(entry.first().unwrap_or(&Value::Null), key);
            if comparison == Ordering::Less {
                continue; // this entry, and everything to its left, is too small
            }
            if !page.is_leaf() {
                self.search_index_at(left_child, depth + 1, key, rowids)?;
            }
            if comparison == Ordering::Greater {
                return Ok(()); // everything from here on is too big
            }
            // The last column of an index entry is the rowid.
            match entry.last() {
                Some(&Value::Integer(rowid)) => rowids.push(rowid),
                _ => return Err(Error::new("index entry without a rowid")),
            }
        }
        if !page.is_leaf() {
            self.search_index_at(page.right_most_pointer()?, depth + 1, key, rowids)?;
        }
        Ok(())
    }

    /// Reads a cell's payload. A payload too big for its page keeps only its
    /// first part here. The rest goes in a chain of overflow pages, each of
    /// which starts with the number of the next one.
    fn read_payload(&self, cell: &mut Cursor, size: i64, table_leaf: bool) -> Result<Vec<u8>> {
        let usable = self.database.usable_size;
        // A payload can't be bigger than the whole file.
        let file_bytes = self.database.page_count.saturating_mul(usable as u64);
        let size = usize::try_from(size)
            .ok()
            .filter(|&size| size as u64 <= file_bytes)
            .ok_or_else(|| Error::new(format!("database disk image is malformed (payload size {size})")))?;
        let max_local = if table_leaf { usable - 35 } else { (usable - 12) * 64 / 255 - 23 };
        if size <= max_local {
            return Ok(cell.take(size)?.to_vec());
        }

        // How much stays on the page comes from this formula in the file format docs.
        let min_local = (usable - 12) * 32 / 255 - 23;
        let mut local = min_local + (size - min_local) % (usable - 4);
        if local > max_local {
            local = min_local;
        }

        let mut payload = Vec::with_capacity(size);
        payload.extend_from_slice(cell.take(local)?);
        let mut overflow_page = cell.u32()?;
        while payload.len() < size {
            let overflow = self.database.page(overflow_page)?;
            let mut reader = Cursor::new(&overflow.data, 0);
            overflow_page = reader.u32()?;
            let chunk = (size - payload.len()).min(usable - 4);
            payload.extend_from_slice(reader.take(chunk)?);
        }
        Ok(payload)
    }
}
