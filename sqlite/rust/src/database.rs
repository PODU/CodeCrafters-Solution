//! A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html

use std::cell::RefCell;
use std::collections::HashMap;
use std::fs::File;
use std::io::{ErrorKind, Read, Seek, SeekFrom};
use std::path::Path;
use std::rc::Rc;

use crate::btree::BTree;
use crate::cursor::Cursor;
use crate::page::Page;
use crate::records;
use crate::values::Value;
use crate::{Error, Result};

const MAGIC: &[u8] = b"SQLite format 3\0";
const CACHE_SIZE: usize = 256;

/// A row of sqlite_schema: one table, index, view or trigger.
pub struct SchemaEntry {
    pub entry_type: String,
    pub name: String,
    pub table_name: String,
    pub root_page: u32,
    pub sql: Option<String>, // None for the indexes SQLite makes itself
}

#[derive(Clone, Copy)]
pub enum TextEncoding {
    Utf8,
    Utf16Le,
    Utf16Be,
}

impl TextEncoding {
    /// Bytes that aren't valid in the encoding turn into U+FFFD.
    pub fn decode(self, bytes: &[u8]) -> String {
        match self {
            TextEncoding::Utf8 => String::from_utf8_lossy(bytes).into_owned(),
            TextEncoding::Utf16Le => utf16(bytes, u16::from_le_bytes),
            TextEncoding::Utf16Be => utf16(bytes, u16::from_be_bytes),
        }
    }
}

fn utf16(bytes: &[u8], unit: fn([u8; 2]) -> u16) -> String {
    let units = bytes.as_chunks::<2>().0.iter().map(|&pair| unit(pair));
    let mut text: String = char::decode_utf16(units)
        .map(|c| c.unwrap_or(char::REPLACEMENT_CHARACTER))
        .collect();
    if bytes.len() % 2 == 1 {
        text.push(char::REPLACEMENT_CHARACTER);
    }
    text
}

pub struct Database {
    pub page_size: usize,
    /// The page size minus the bytes some extensions reserve at the end of each page.
    pub usable_size: usize,
    pub text_encoding: TextEncoding,
    /// How many pages the file holds, from its length.
    pub page_count: u64,
    file: File,
    // Lookups by rowid keep coming back to the same few interior pages, so keep
    // the most recently used pages around.
    cache: RefCell<PageCache>,
}

impl Database {
    pub fn open(path: &Path) -> Result<Database> {
        let mut file = File::open(path)?;
        let mut header = [0u8; 100];
        match file.read_exact(&mut header) {
            Err(e) if e.kind() == ErrorKind::UnexpectedEof => return Err(not_a_database()),
            result => result?,
        }
        if !header.starts_with(MAGIC) {
            return Err(not_a_database());
        }

        let size = usize::from(Cursor::new(&header, 16).u16()?);
        let page_size = if size == 1 { 65536 } else { size }; // 65536 doesn't fit in two bytes, so it's stored as 1
        // A power of two from 512 up, and the usable part must be at least 480 bytes.
        if page_size < 512 || !page_size.is_power_of_two() || page_size - usize::from(header[20]) < 480 {
            return Err(not_a_database());
        }
        let usable_size = page_size - usize::from(header[20]);
        let text_encoding = match Cursor::new(&header, 56).u32()? {
            2 => TextEncoding::Utf16Le,
            3 => TextEncoding::Utf16Be,
            _ => TextEncoding::Utf8,
        };
        let page_count = file.metadata()?.len() / page_size as u64;
        Ok(Database { page_size, usable_size, text_encoding, page_count, file, cache: RefCell::default() })
    }

    /// Pages are numbered from 1.
    pub fn page(&self, number: u32) -> Result<Rc<Page>> {
        if let Some(page) = self.cache.borrow_mut().get(number) {
            return Ok(page);
        }
        if number == 0 {
            return Err(Error::new("there's no page 0"));
        }
        let mut data = vec![0u8; self.page_size];
        let start = u64::from(number - 1) * self.page_size as u64;
        // &File reads too, so a shared reference to the database is enough.
        let mut file = &self.file;
        file.seek(SeekFrom::Start(start))?;
        file.read_exact(&mut data).map_err(|e| match e.kind() {
            ErrorKind::UnexpectedEof => Error::new(format!("page {number} is past the end of the file")),
            _ => e.into(),
        })?;
        let page = Rc::new(Page::new(number, data));
        self.cache.borrow_mut().insert(number, Rc::clone(&page));
        Ok(page)
    }

    /// sqlite_schema is an ordinary table whose b-tree is rooted at page 1.
    pub fn schema(&self) -> Result<Vec<SchemaEntry>> {
        let mut entries = Vec::new();
        BTree::new(self).scan_table(1, &mut |_rowid, payload| {
            let row = records::decode(payload, self.text_encoding)?;
            let text = |i: usize| match row.get(i) {
                Some(Value::Text(text)) => Some(text.clone()),
                _ => None,
            };
            entries.push(SchemaEntry {
                entry_type: text(0).unwrap_or_default(),
                name: text(1).unwrap_or_default(),
                table_name: text(2).unwrap_or_default(),
                root_page: match row.get(3) {
                    Some(&Value::Integer(page)) => page as u32,
                    _ => 0,
                },
                sql: text(4),
            });
            Ok(())
        })?;
        Ok(entries)
    }
}

fn not_a_database() -> Error {
    Error::new("file is not a database")
}

/// Least recently used goes first. Each page remembers when it was last used,
/// and with only 256 pages, finding the oldest one is a quick scan.
#[derive(Default)]
struct PageCache {
    pages: HashMap<u32, (Rc<Page>, u64)>,
    clock: u64,
}

impl PageCache {
    fn get(&mut self, number: u32) -> Option<Rc<Page>> {
        self.clock += 1;
        let (page, last_used) = self.pages.get_mut(&number)?;
        *last_used = self.clock;
        Some(Rc::clone(page))
    }

    fn insert(&mut self, number: u32, page: Rc<Page>) {
        if self.pages.len() >= CACHE_SIZE {
            if let Some(oldest) = self.pages.iter().min_by_key(|(_, (_, last_used))| *last_used).map(|(&number, _)| number) {
                self.pages.remove(&oldest);
            }
        }
        self.clock += 1;
        self.pages.insert(number, (page, self.clock));
    }
}
