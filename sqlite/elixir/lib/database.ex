defmodule Database do
  @moduledoc "A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html"

  defmodule SchemaEntry do
    @moduledoc "A row of sqlite_schema: one table, index, view or trigger."
    defstruct [:type, :name, :table_name, :root_page, :sql]
  end

  defmodule Error do
    @moduledoc "The file can't be read as a database."
    defexception [:message]
  end

  # usable_size is the page size minus the bytes some extensions reserve at
  # the end of each page. pages and ages are the page cache (see page/2).
  defstruct [:file, :page_size, :usable_size, :text_encoding, :pages, :ages]

  @cache_size 256

  def open(path) do
    file =
      case File.open(path, [:read, :binary, :raw]) do
        {:ok, file} -> file
        {:error, reason} -> raise Error, "can't open #{path}: #{:file.format_error(reason)}"
      end

    case :file.pread(file, 0, 100) do
      {:ok,
       <<"SQLite format 3", 0, size::16, _versions::16, reserved, _::binary-size(35),
         encoding::32, _::binary>> = header}
      when byte_size(header) == 100 ->
        # 65536 doesn't fit in two bytes, so it's stored as 1.
        page_size = if size == 1, do: 65536, else: size

        %Database{
          file: file,
          page_size: page_size,
          usable_size: page_size - reserved,
          text_encoding: text_encoding(encoding),
          pages: :ets.new(:pages, [:set, :private]),
          ages: :ets.new(:ages, [:ordered_set, :private])
        }

      _ ->
        File.close(file)
        raise Error, "file is not a database"
    end
  end

  def close(%Database{file: file}), do: File.close(file)

  defp text_encoding(2), do: {:utf16, :little}
  defp text_encoding(3), do: {:utf16, :big}
  defp text_encoding(_), do: :utf8

  @doc """
  Pages are numbered from 1. Lookups by rowid keep coming back to the same few
  interior pages, so the most recently used pages are kept in an ETS table.
  The ages table orders them by last use, so the oldest is the one to drop.
  """
  def page(%Database{} = database, number) do
    case :ets.lookup(database.pages, number) do
      [{^number, page, used}] ->
        :ets.delete(database.ages, used)
        remember(database, page)

      [] ->
        page = Page.new(number, read_page(database, number))
        remember(database, page)
        evict(database)
        page
    end
  end

  defp read_page(%Database{file: file, page_size: page_size}, number) do
    case :file.pread(file, (number - 1) * page_size, page_size) do
      {:ok, data} when byte_size(data) == page_size -> data
      _ -> raise Error, "page #{number} is past the end of the file"
    end
  end

  defp remember(database, %Page{number: number} = page) do
    used = System.unique_integer([:monotonic])
    :ets.insert(database.pages, {number, page, used})
    :ets.insert(database.ages, {used, number})
    page
  end

  defp evict(database) do
    if :ets.info(database.pages, :size) > @cache_size do
      oldest = :ets.first(database.ages)
      [{^oldest, number}] = :ets.lookup(database.ages, oldest)
      :ets.delete(database.ages, oldest)
      :ets.delete(database.pages, number)
    end
  end

  @doc "sqlite_schema is an ordinary table whose b-tree is rooted at page 1."
  def schema(database) do
    database
    |> BTree.table_rows(1)
    |> Enum.map(fn {_rowid, payload} ->
      [type, name, table_name, root_page, sql | _] =
        Records.decode(payload, database.text_encoding)

      %SchemaEntry{
        type: type,
        name: name,
        table_name: table_name,
        root_page: root_page || 0,
        sql: sql
      }
    end)
  end
end
