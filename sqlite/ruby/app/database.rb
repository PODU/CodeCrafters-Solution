# frozen_string_literal: true

require_relative "btree"
require_relative "cursor"
require_relative "page"
require_relative "records"

# A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html
class Database
  # The file isn't a database, or not one this can read.
  class Error < StandardError; end

  # A row of sqlite_schema: one table, index, view or trigger.
  SchemaEntry = Data.define(:type, :name, :table_name, :root_page, :sql)

  MAGIC = "SQLite format 3\0".b.freeze
  # Lookups by rowid keep coming back to the same few interior pages, so keep
  # the most recently used pages around.
  CACHE_SIZE = 256

  attr_reader :page_size, :text_encoding
  # The page size minus the bytes some extensions reserve at the end of each page.
  attr_reader :usable_size

  # Like File.open: with a block, the file is closed when the block is done.
  def self.open(path)
    database = new(File.open(path, "rb"))
    return database unless block_given?

    begin
      yield database
    ensure
      database.close
    end
  end

  def initialize(file)
    @file = file
    header = file.read(100)
    if header.nil? || header.bytesize < 100 || !header.start_with?(MAGIC)
      file.close
      raise Error, "file is not a database"
    end

    size = Cursor.new(header, 16).u16
    @page_size = size == 1 ? 65_536 : size # 65536 doesn't fit in two bytes, so it's stored as 1
    @usable_size = @page_size - header.getbyte(20)
    @text_encoding = case Cursor.new(header, 56).u32
                     when 2 then Encoding::UTF_16LE
                     when 3 then Encoding::UTF_16BE
                     else Encoding::UTF_8
                     end
    # A Hash remembers insertion order, so the first key is the least recently used.
    @cache = {}
  end

  # Pages are numbered from 1.
  def page(number)
    cached = @cache.delete(number)
    return @cache[number] = cached if cached

    @file.seek((number - 1) * @page_size)
    data = @file.read(@page_size)
    if data.nil? || data.bytesize < @page_size
      raise Error, "page #{number} is past the end of the file"
    end

    @cache.shift if @cache.size >= CACHE_SIZE
    @cache[number] = Page.new(number, data)
  end

  # sqlite_schema is an ordinary table whose b-tree is rooted at page 1.
  def schema
    entries = []
    BTree.new(self).scan_table(1) do |_rowid, payload|
      type, name, table_name, root_page, sql = Records.decode(payload, @text_encoding)
      entries << SchemaEntry.new(type, name, table_name, root_page || 0, sql)
    end
    entries
  end

  def close
    @file.close
  end
end
