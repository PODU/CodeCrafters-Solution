# frozen_string_literal: true

require_relative "cursor"
require_relative "page"
require_relative "records"
require_relative "values"

# Walks the b-trees that hold tables and indexes.
#
# Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
# cells hold a child page plus the largest rowid in that child. Index entries
# live in interior cells as well as leaves, so a search has to look at both.
class BTree
  def initialize(database)
    @database = database
  end

  # Yields the rowid and payload of every row of a table, in rowid order.
  def scan_table(root_page, &visitor)
    page = @database.page(root_page)
    page.cell_count.times do |i|
      cell = page.cell(i)
      if page.leaf?
        size = cell.varint
        rowid = cell.varint
        yield rowid, read_payload(cell, size, true)
      else
        scan_table(cell.u32, &visitor)
      end
    end
    scan_table(page.right_most_pointer, &visitor) unless page.leaf?
  end

  # Yields the payload of every entry of an index, or of a WITHOUT ROWID
  # table (which is stored the same way), in key order.
  def scan_index(root_page, &visitor)
    page = @database.page(root_page)
    page.cell_count.times do |i|
      cell = page.cell(i)
      scan_index(cell.u32, &visitor) unless page.leaf? # the entries smaller than this one
      size = cell.varint
      yield read_payload(cell, size, false)
    end
    scan_index(page.right_most_pointer, &visitor) unless page.leaf?
  end

  # Counts rows without decoding any of them. Works for index b-trees too,
  # whose interior cells are entries as well.
  def count_rows(root_page)
    page = @database.page(root_page)
    return page.cell_count if page.leaf?

    count = page.type == Page::INTERIOR_INDEX ? page.cell_count : 0
    count += count_rows(page.right_most_pointer)
    page.cell_count.times { |i| count += count_rows(page.cell(i).u32) }
    count
  end

  # Finds one row by rowid, or returns nil if there's no such row.
  def find_row(root_page, rowid)
    page = @database.page(root_page)
    until page.leaf?
      # The row is under the first cell whose key is at least the rowid,
      # or under the right-most pointer if every key is smaller.
      child = page.right_most_pointer
      low = 0
      high = page.cell_count - 1
      while low <= high
        middle = (low + high) / 2
        cell = page.cell(middle)
        left_child = cell.u32
        if cell.varint >= rowid
          child = left_child
          high = middle - 1
        else
          low = middle + 1
        end
      end
      page = @database.page(child)
    end

    low = 0
    high = page.cell_count - 1
    while low <= high
      middle = (low + high) / 2
      cell = page.cell(middle)
      size = cell.varint
      key = cell.varint
      if key == rowid
        return read_payload(cell, size, true)
      elsif key < rowid
        low = middle + 1
      else
        high = middle - 1
      end
    end
    nil
  end

  # Yields the rowid of every index entry whose first column equals key.
  # Entries are sorted, so whole subtrees that are all too small or all too
  # big get skipped without being read.
  def search_index(root_page, key, &rowids)
    page = @database.page(root_page)
    page.cell_count.times do |i|
      cell = page.cell(i)
      left_child = page.leaf? ? nil : cell.u32
      size = cell.varint
      entry = Records.decode(read_payload(cell, size, false), @database.text_encoding)
      comparison = Values.compare(entry.first, key)
      next if comparison.negative? # this entry, and everything to its left, is too small

      search_index(left_child, key, &rowids) unless page.leaf?
      return if comparison.positive? # everything from here on is too big

      yield entry.last # the last column of an index entry is the rowid
    end
    search_index(page.right_most_pointer, key, &rowids) unless page.leaf?
  end

  private

  # Reads a cell's payload. A payload too big for its page keeps only its
  # first part here. The rest goes in a chain of overflow pages, each of
  # which starts with the number of the next one.
  def read_payload(cell, size, table_leaf)
    usable = @database.usable_size
    max_local = table_leaf ? usable - 35 : ((usable - 12) * 64 / 255) - 23
    return cell.take(size) if size <= max_local

    # How much stays on the page comes from this formula in the file format docs.
    min_local = ((usable - 12) * 32 / 255) - 23
    local = min_local + ((size - min_local) % (usable - 4))
    local = min_local if local > max_local

    payload = cell.data.byteslice(cell.position, local)
    overflow_page = Cursor.new(cell.data, cell.position + local).u32
    while payload.bytesize < size
      overflow = @database.page(overflow_page)
      overflow_page = Cursor.new(overflow.data, 0).u32
      chunk = [size - payload.bytesize, usable - 4].min
      payload << overflow.data.byteslice(4, chunk)
    end
    payload
  end
end
