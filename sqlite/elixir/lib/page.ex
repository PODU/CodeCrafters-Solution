defmodule Page do
  @moduledoc """
  One b-tree page. The page header comes first, then an array of 2-byte
  pointers to the cells, which live at the far end of the page.
  Page 1 is special: the 100-byte file header sits in front of its page header.

  The page types are 0x02 and 0x05 for interior index and table pages, and
  0x0A and 0x0D for leaf index and table pages.
  """

  @interior_index 0x02
  @leaf_index 0x0A
  @leaf_table 0x0D

  defstruct [:number, :data, :header]

  def new(number, data) do
    %Page{number: number, data: data, header: if(number == 1, do: 100, else: 0)}
  end

  def type(%Page{data: data, header: header}) do
    <<_::binary-size(header), type, _::binary>> = data
    type
  end

  def leaf?(page), do: type(page) in [@leaf_table, @leaf_index]

  def index?(page), do: type(page) in [@interior_index, @leaf_index]

  def cell_count(%Page{data: data, header: header}) do
    skip = header + 3
    <<_::binary-size(skip), count::16, _::binary>> = data
    count
  end

  @doc "Interior pages point at one more child than they have cells: the right-most one."
  def right_most_pointer(%Page{data: data, header: header}) do
    skip = header + 8
    <<_::binary-size(skip), pointer::32, _::binary>> = data
    pointer
  end

  @doc "Where cell i starts, counted from the start of the page (even on page 1)."
  def cell_offset(%Page{data: data, header: header} = page, i) do
    header_size = if leaf?(page), do: 8, else: 12
    skip = header + header_size + 2 * i
    <<_::binary-size(skip), offset::16, _::binary>> = data
    offset
  end

  @doc "The page from the start of cell i onwards. It's a sub-binary, so nothing is copied."
  def cell(%Page{data: data} = page, i) do
    offset = cell_offset(page, i)
    <<_::binary-size(offset), cell::binary>> = data
    cell
  end
end
