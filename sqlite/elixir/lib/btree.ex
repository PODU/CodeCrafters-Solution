defmodule BTree do
  @moduledoc """
  Walks the b-trees that hold tables and indexes.

  Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
  cells hold a child page plus the largest rowid in that child. Index entries
  live in interior cells as well as leaves, so a search has to look at both.
  """

  @doc "Every row of a table, in rowid order, as a lazy stream of `{rowid, payload}`."
  def table_rows(database, page_number) do
    page = Database.page(database, page_number)

    if Page.leaf?(page) do
      Stream.map(cells(page), fn i ->
        {size, rest} = Varint.read(Page.cell(page, i))
        {rowid, rest} = Varint.read(rest)
        {rowid, read_payload(database, rest, size, true)}
      end)
    else
      children = Enum.map(cells(page), &left_child(page, &1)) ++ [Page.right_most_pointer(page)]
      Stream.flat_map(children, &table_rows(database, &1))
    end
  end

  @doc """
  Every entry of an index, in index order, as a lazy stream of payloads.
  A WITHOUT ROWID table is stored this way too.
  """
  def index_entries(database, page_number) do
    page = Database.page(database, page_number)

    if Page.leaf?(page) do
      Stream.map(cells(page), fn i ->
        {size, rest} = Varint.read(Page.cell(page, i))
        read_payload(database, rest, size, false)
      end)
    else
      # Each cell's subtree comes before the cell's own entry.
      cells(page)
      |> Stream.flat_map(fn i ->
        <<left_child::32, rest::binary>> = Page.cell(page, i)
        {size, rest} = Varint.read(rest)
        Stream.concat(index_entries(database, left_child), [read_payload(database, rest, size, false)])
      end)
      |> Stream.concat(Stream.flat_map([Page.right_most_pointer(page)], &index_entries(database, &1)))
    end
  end

  @doc "Counts rows, or index entries, without decoding any of them."
  def count_rows(database, page_number) do
    page = Database.page(database, page_number)

    if Page.leaf?(page) do
      Page.cell_count(page)
    else
      # Interior cells of an index hold entries of their own.
      own = if Page.index?(page), do: Page.cell_count(page), else: 0
      first = own + count_rows(database, Page.right_most_pointer(page))

      Enum.reduce(cells(page), first, fn i, count ->
        count + count_rows(database, left_child(page, i))
      end)
    end
  end

  @doc "Finds one row's payload by rowid, or returns nil if there's no such row."
  def find_row(database, root_page, rowid) do
    page = Database.page(database, root_page)
    last = Page.cell_count(page) - 1

    if Page.leaf?(page) do
      find_in_leaf(database, page, rowid, 0, last)
    else
      # The row is under the first cell whose key is at least the rowid, or
      # under the right-most pointer if every key is smaller.
      child = find_child(page, rowid, 0, last, Page.right_most_pointer(page))
      find_row(database, child, rowid)
    end
  end

  defp find_child(_page, _rowid, low, high, child) when low > high, do: child

  defp find_child(page, rowid, low, high, child) do
    middle = div(low + high, 2)
    <<left_child::32, rest::binary>> = Page.cell(page, middle)
    {key, _} = Varint.read(rest)

    if key >= rowid,
      do: find_child(page, rowid, low, middle - 1, left_child),
      else: find_child(page, rowid, middle + 1, high, child)
  end

  defp find_in_leaf(_database, _page, _rowid, low, high) when low > high, do: nil

  defp find_in_leaf(database, page, rowid, low, high) do
    middle = div(low + high, 2)
    {size, rest} = Varint.read(Page.cell(page, middle))
    {key, rest} = Varint.read(rest)

    cond do
      key == rowid -> read_payload(database, rest, size, true)
      key < rowid -> find_in_leaf(database, page, rowid, middle + 1, high)
      true -> find_in_leaf(database, page, rowid, low, middle - 1)
    end
  end

  @doc """
  The rowid of every index entry whose first column equals key, in index order.
  Entries are sorted, so whole subtrees that are all too small or all too big
  get skipped without being read.
  """
  def search_index(database, root_page, key) do
    database |> search_index(root_page, key, []) |> Enum.reverse()
  end

  # rowids are collected newest first.
  defp search_index(database, page_number, key, rowids) do
    page = Database.page(database, page_number)
    leaf = Page.leaf?(page)

    result =
      Enum.reduce_while(cells(page), rowids, fn i, rowids ->
        {left_child, cell} =
          case Page.cell(page, i) do
            cell when leaf -> {nil, cell}
            <<left_child::32, cell::binary>> -> {left_child, cell}
          end

        {size, cell} = Varint.read(cell)
        entry = Records.decode(read_payload(database, cell, size, false), database.text_encoding)

        case Values.compare(hd(entry), key) do
          # This entry, and everything to its left, is too small.
          :lt ->
            {:cont, rowids}

          comparison ->
            rowids = if leaf, do: rowids, else: search_index(database, left_child, key, rowids)

            if comparison == :gt do
              # Everything from here on is too big.
              {:halt, {:done, rowids}}
            else
              # The last column of an index entry is the rowid.
              {:cont, [List.last(entry) | rowids]}
            end
        end
      end)

    case result do
      {:done, rowids} -> rowids
      rowids when leaf -> rowids
      rowids -> search_index(database, Page.right_most_pointer(page), key, rowids)
    end
  end

  defp cells(page), do: 0..(Page.cell_count(page) - 1)//1

  defp left_child(page, i) do
    <<child::32, _::binary>> = Page.cell(page, i)
    child
  end

  # Reads a cell's payload. A payload too big for its page keeps only its
  # first part here. The rest goes in a chain of overflow pages, each of which
  # starts with the number of the next one.
  defp read_payload(database, cell, size, table_leaf) do
    usable = database.usable_size
    max_local = if table_leaf, do: usable - 35, else: div((usable - 12) * 64, 255) - 23

    if size <= max_local do
      <<payload::binary-size(size), _::binary>> = cell
      payload
    else
      # How much stays on the page comes from this formula in the file format docs.
      min_local = div((usable - 12) * 32, 255) - 23
      local = min_local + rem(size - min_local, usable - 4)
      local = if local > max_local, do: min_local, else: local

      <<first::binary-size(local), overflow_page::32, _::binary>> = cell
      IO.iodata_to_binary([first | read_overflow(database, overflow_page, size - local)])
    end
  end

  defp read_overflow(_database, _page_number, remaining) when remaining <= 0, do: []

  defp read_overflow(database, page_number, remaining) do
    %Page{data: data} = Database.page(database, page_number)
    chunk = min(remaining, database.usable_size - 4)
    <<next::32, part::binary-size(chunk), _::binary>> = data
    [part | read_overflow(database, next, remaining - chunk)]
  end
end
