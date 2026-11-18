//! One b-tree page. The page header comes first, then an array of 2-byte
//! pointers to the cells, which live at the far end of the page.
//! Page 1 is special: the 100-byte file header sits in front of its page header.

use crate::cursor::Cursor;
use crate::{Error, Result};

const INTERIOR_INDEX: u8 = 0x02;
const INTERIOR_TABLE: u8 = 0x05;
const LEAF_INDEX: u8 = 0x0A;
const LEAF_TABLE: u8 = 0x0D;

pub struct Page {
    pub data: Vec<u8>,
    header: usize,
}

impl Page {
    pub fn new(number: u32, data: Vec<u8>) -> Self {
        let header = if number == 1 { 100 } else { 0 };
        Page { data, header }
    }

    fn page_type(&self) -> u8 {
        self.data.get(self.header).copied().unwrap_or(0)
    }

    /// Errors unless this looks like a b-tree page at all.
    pub fn check_btree(&self, number: u32) -> Result<()> {
        if matches!(self.page_type(), INTERIOR_INDEX | INTERIOR_TABLE | LEAF_INDEX | LEAF_TABLE) {
            Ok(())
        } else {
            Err(Error::new(format!("database disk image is malformed (page {number} is not a b-tree page)")))
        }
    }

    pub fn is_leaf(&self) -> bool {
        matches!(self.page_type(), LEAF_TABLE | LEAF_INDEX)
    }

    /// Index b-trees (which WITHOUT ROWID tables use too) keep entries in interior cells.
    pub fn is_index(&self) -> bool {
        matches!(self.page_type(), INTERIOR_INDEX | LEAF_INDEX)
    }

    pub fn cell_count(&self) -> Result<usize> {
        Ok(usize::from(Cursor::new(&self.data, self.header + 3).u16()?))
    }

    /// Interior pages point at one more child than they have cells: the right-most one.
    pub fn right_most_pointer(&self) -> Result<u32> {
        Cursor::new(&self.data, self.header + 8).u32()
    }

    /// Where cell i starts, counted from the start of the page (even on page 1).
    fn cell_offset(&self, i: usize) -> Result<usize> {
        let header_size = if self.is_leaf() { 8 } else { 12 };
        Ok(usize::from(Cursor::new(&self.data, self.header + header_size + 2 * i).u16()?))
    }

    pub fn cell(&self, i: usize) -> Result<Cursor<'_>> {
        Ok(Cursor::new(&self.data, self.cell_offset(i)?))
    }
}
