defmodule Query do
  @moduledoc "Runs a SELECT against one table, using an index when the WHERE clause allows it."

  alias Sql.CreateTable

  defmodule Error do
    @moduledoc "A mistake in the query itself, like a table that doesn't exist."
    defexception [:message]
  end

  @doc "The output comes back as iodata, one line per row."
  def run(database, %Sql.Select{} = select) do
    schema = Database.schema(database)

    table =
      Enum.find(schema, &(&1.type == "table" and same_name?(&1.table_name, select.table))) ||
        raise(Error, "no such table: #{select.table}")

    definition = Sql.parse_create_table(table.sql)

    columns = expand_star(select.columns, definition)
    Enum.each(columns, &check_columns(&1, definition))
    if select.where, do: check_columns(select.where, definition)

    # COUNT(*) on its own: no need to look at the rows themselves.
    counting = :count_star in columns

    if counting and length(columns) > 1,
      do: raise(Error, "COUNT(*) can't be mixed with other columns here")

    if counting and select.where == nil do
      "#{BTree.count_rows(database, table.root_page)}\n"
    else
      rows =
        schema
        |> candidates(database, table, definition, select.where)
        |> Stream.map(fn {rowid, payload} ->
          values = Records.decode(payload, database.text_encoding)
          values = definition |> CreateTable.declared_order(values) |> List.to_tuple()
          %{rowid: rowid, values: values, definition: definition}
        end)
        |> Stream.filter(&(select.where == nil or truthy?(evaluate(select.where, &1))))
        |> limit(select.limit)

      if counting do
        "#{Enum.count(rows)}\n"
      else
        Enum.map(rows, fn row ->
          [Enum.map_intersperse(columns, "|", &Values.format(evaluate(&1, row))), ?\n]
        end)
      end
    end
  end

  defp limit(rows, nil), do: rows
  defp limit(rows, limit), do: Stream.take(rows, limit)

  # The rows that might match, as {rowid, payload}. With an index on a column
  # the WHERE clause pins to one value, that's only the rows the index points
  # at. Otherwise it's every row in the table.
  #
  # A WITHOUT ROWID table is itself an index with no rowids, and other indexes
  # on it point at its key rather than a rowid, so it always gets read in full.
  defp candidates(_schema, database, table, %CreateTable{primary_key: key}, _where)
       when key != nil do
    database |> BTree.index_entries(table.root_page) |> Stream.map(&{nil, &1})
  end

  defp candidates(schema, database, table, _definition, where) do
    Enum.find_value(schema, &index_rows(&1, database, table, where)) ||
      BTree.table_rows(database, table.root_page)
  end

  # Indexes without SQL are SQLite's own, for UNIQUE constraints.
  defp index_rows(%{type: "index", sql: sql} = entry, database, table, where)
       when is_binary(sql) do
    with true <- same_name?(entry.table_name, table.table_name),
         {:ok, %Sql.CreateIndex{partial: false, columns: [column | _]}} <- parse_index(sql),
         key when is_binary(key) <- equality_key(where, column) do
      database
      |> BTree.search_index(entry.root_page, key)
      |> Stream.map(&{&1, BTree.find_row(database, table.root_page, &1)})
      |> Stream.reject(fn {_rowid, payload} -> payload == nil end)
    else
      _ -> nil
    end
  end

  defp index_rows(_entry, _database, _table, _where), do: nil

  defp parse_index(sql) do
    {:ok, Sql.parse_create_index(sql)}
  rescue
    # An index on an expression, which the parser doesn't follow.
    ArgumentError -> :error
  end

  # If every matching row must have column = some literal, returns that literal.
  # That holds for "column = literal" on its own, or as one side of an AND.
  # Text keys only: the index stores numbers and text differently, and a
  # numeric literal against a text column would need type conversions.
  defp equality_key({:binary, "AND", left, right}, column),
    do: equality_key(left, column) || equality_key(right, column)

  defp equality_key({:binary, "=", {:column, name}, {:literal, value}}, column)
       when is_binary(value),
       do: if(same_name?(name, column), do: value)

  defp equality_key({:binary, "=", {:literal, value}, {:column, name}}, column)
       when is_binary(value),
       do: if(same_name?(name, column), do: value)

  defp equality_key(_where, _column), do: nil

  defp expand_star(columns, definition) do
    Enum.flat_map(columns, fn
      :star -> Enum.map(definition.columns, &{:column, &1})
      column -> [column]
    end)
  end

  defp check_columns({:column, name}, definition) do
    if index_of(definition, name) == nil and
         (definition.primary_key != nil or not rowid_name?(name)),
      do: raise(Error, "no such column: #{name}")
  end

  defp check_columns({:binary, _operator, left, right}, definition) do
    check_columns(left, definition)
    check_columns(right, definition)
  end

  defp check_columns(_expr, _definition), do: :ok

  defp rowid_name?(name), do: String.downcase(name) in ~w(rowid oid _rowid_)

  defp same_name?(a, b), do: String.downcase(a) == String.downcase(b)

  defp index_of(definition, name), do: Enum.find_index(definition.columns, &same_name?(&1, name))

  # A row is a map of its rowid, its decoded values (a tuple) and the table
  # definition. The INTEGER PRIMARY KEY column is filled in from the rowid.
  defp column_value(%{rowid: rowid, values: values, definition: definition}, name) do
    rowid_alias = definition.rowid_alias

    case index_of(definition, name) do
      # check_columns already made sure this is rowid, oid or _rowid_.
      nil ->
        rowid

      ^rowid_alias ->
        rowid

      index ->
        # Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
        value = if index < tuple_size(values), do: elem(values, index)

        if is_integer(value) and CreateTable.real?(definition, index),
          do: value * 1.0,
          else: value
    end
  end

  # Booleans come out as 1, 0 or nil (unknown), as in SQL.
  defp evaluate({:column, name}, row), do: column_value(row, name)
  defp evaluate({:literal, value}, _row), do: value

  defp evaluate({:binary, "AND", left, right}, row) do
    a = evaluate(left, row)

    if a != nil and not truthy?(a) do
      0
    else
      b = evaluate(right, row)

      cond do
        b != nil and not truthy?(b) -> 0
        a == nil or b == nil -> nil
        true -> 1
      end
    end
  end

  defp evaluate({:binary, "OR", left, right}, row) do
    a = evaluate(left, row)

    if truthy?(a) do
      1
    else
      b = evaluate(right, row)

      cond do
        truthy?(b) -> 1
        a == nil or b == nil -> nil
        true -> 0
      end
    end
  end

  defp evaluate({:binary, operator, left, right}, row),
    do: compare(operator, evaluate(left, row), evaluate(right, row))

  # Anything compared with NULL is unknown.
  defp compare(_operator, nil, _b), do: nil
  defp compare(_operator, _a, nil), do: nil

  defp compare(operator, a, b) do
    order = Values.compare_loosely(a, b)

    result =
      case operator do
        "=" -> order == :eq
        "!=" -> order != :eq
        "<" -> order == :lt
        "<=" -> order != :gt
        ">" -> order == :gt
        ">=" -> order != :lt
      end

    if result, do: 1, else: 0
  end

  defp truthy?(nil), do: false
  defp truthy?(text) when is_binary(text), do: truthy?(Values.parse_number(text))
  defp truthy?({:blob, _}), do: false
  defp truthy?(number), do: number != 0
end
