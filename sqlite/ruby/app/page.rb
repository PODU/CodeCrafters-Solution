# frozen_string_literal: true

require_relative "cursor"

# One b-tree page. The page header comes first, then an array of 2-byte
# pointers to the cells, which live at the far end of the page.
# Page 1 is special: the 100-byte file header sits in front of its page header.
class Page
  INTERIOR_INDEX = 0x02
  INTERIOR_TABLE = 0x05
  LEAF_INDEX = 0x0A
  LEAF_TABLE = 0x0D

  attr_reader :number, :data

  def initialize(number, data)
    @number = number
    @data = data
    @header = number == 1 ? 100 : 0
  end

  def type = @data.getbyte(@header)

  def leaf? = type == LEAF_TABLE || type == LEAF_INDEX

  def cell_count = Cursor.new(@data, @header + 3).u16

  # Interior pages point at one more child than they have cells: the right-most one.
  def right_most_pointer = Cursor.new(@data, @header + 8).u32

  # Where cell i starts, counted from the start of the page (even on page 1).
  def cell_offset(i)
    header_size = leaf? ? 8 : 12
    Cursor.new(@data, @header + header_size + (2 * i)).u16
  end

  def cell(i) = Cursor.new(@data, cell_offset(i))
end
