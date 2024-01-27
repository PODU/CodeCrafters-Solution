defmodule Sql do
  @moduledoc """
  A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
  plus enough of CREATE TABLE and CREATE INDEX to read the schema.

  Expressions are `{:column, name}`, `{:literal, value}`,
  `{:binary, operator, left, right}`, `:count_star` and `:star`.
  """

  defmodule Select do
    @moduledoc "where and limit are nil when the query doesn't have them."
    defstruct [:columns, :table, :where, :limit]
  end

  defmodule CreateTable do
    @moduledoc """
    The columns of a table, in the order they're stored, with their declared
    types ("" if none). rowid_alias is the index of the INTEGER PRIMARY KEY
    column, or nil. That column is stored as NULL, because its real value is
    the rowid.

    primary_key is the indexes of the PRIMARY KEY columns, in key order, for a
    WITHOUT ROWID table, and nil for any other. Such a table has no rowid and
    is stored as an index: each record holds the key columns first, then the rest.
    """
    defstruct [:name, :columns, :types, :rowid_alias, :primary_key]

    @doc "Puts a WITHOUT ROWID table's values back in the order the columns were declared."
    def declared_order(%CreateTable{primary_key: nil}, values), do: values

    def declared_order(%CreateTable{primary_key: key, columns: columns}, values) do
      stored = key ++ Enum.reject(0..(length(columns) - 1)//1, &(&1 in key))

      # Short rows are only ever short columns from the end, so this stays a prefix.
      stored |> Enum.zip(values) |> Enum.sort() |> Enum.map(&elem(&1, 1))
    end

    @doc """
    SQLite stores a whole-number REAL as an integer to save space, and turns
    it back into a REAL when reading. A column has REAL affinity when its type
    mentions REAL, FLOA or DOUB, and not INT.
    https://www.sqlite.org/datatype3.html#determination_of_column_affinity
    """
    def real?(%CreateTable{types: types}, column) do
      type = types |> Enum.at(column) |> String.upcase()

      not Enum.any?(~w(INT CHAR CLOB TEXT BLOB), &String.contains?(type, &1)) and
        Enum.any?(~w(REAL FLOA DOUB), &String.contains?(type, &1))
    end
  end

  defmodule CreateIndex do
    @moduledoc "partial means the index has a WHERE clause of its own, so it only covers some rows."
    defstruct [:name, :table, :columns, :partial]
  end

  @max_integer 0x7FFFFFFFFFFFFFFF

  def parse_select(sql) do
    {select, tokens} = sql |> tokenize() |> select()
    finish(tokens)
    select
  end

  def parse_create_table(sql), do: sql |> tokenize() |> create_table() |> elem(0)
  def parse_create_index(sql), do: sql |> tokenize() |> create_index() |> elem(0)

  # A token is {kind, text}. :word is a keyword or a bare name, :quoted a name
  # in "", `` or [] quotes, :string a '' string. The list ends with {:end, ""}.

  defp tokenize(sql), do: tokenize(sql, sql, [])

  defp tokenize(<<>>, _sql, tokens), do: Enum.reverse([{:end, ""} | tokens])

  defp tokenize("--" <> comment, sql, tokens) do
    case :binary.split(comment, "\n") do
      [_comment, rest] -> tokenize(rest, sql, tokens)
      [_comment] -> tokenize(<<>>, sql, tokens)
    end
  end

  defp tokenize(<<open, rest::binary>>, sql, tokens) when open in [?', ?", ?`, ?[] do
    close = if open == ?[, do: ?], else: open
    {text, rest} = quoted(rest, open, close, sql, [])
    kind = if open == ?', do: :string, else: :quoted
    tokenize(rest, sql, [{kind, text} | tokens])
  end

  defp tokenize(<<c::utf8, rest::binary>> = input, sql, tokens) do
    cond do
      whitespace?(c) ->
        tokenize(rest, sql, tokens)

      digit?(c) or (c == ?. and starts_with_digit?(rest)) ->
        {text, rest} = take_while(input, &(letter_or_digit?(&1) or &1 == ?.), 0)
        tokenize(rest, sql, [{:number, text} | tokens])

      letter?(c) or c == ?_ ->
        {text, rest} = take_while(input, &(letter_or_digit?(&1) or &1 in [?_, ?$]), 0)
        tokenize(rest, sql, [{:word, text} | tokens])

      true ->
        case input do
          <<two::binary-size(2), after_two::binary>> when two in ["<=", ">=", "<>", "!=", "=="] ->
            tokenize(after_two, sql, [{:symbol, two} | tokens])

          _ ->
            tokenize(rest, sql, [{:symbol, <<c::utf8>>} | tokens])
        end
    end
  end

  # A byte that isn't valid UTF-8.
  defp tokenize(<<byte, rest::binary>>, sql, tokens),
    do: tokenize(rest, sql, [{:symbol, <<byte>>} | tokens])

  # A doubled quote stands for one quote character.
  defp quoted(<<a, b, rest::binary>>, open, close, sql, text)
       when a == close and b == close and close != ?],
       do: quoted(rest, open, close, sql, [text, close])

  defp quoted(<<c, rest::binary>>, _open, close, _sql, text) when c == close,
    do: {IO.iodata_to_binary(text), rest}

  defp quoted(<<c, rest::binary>>, open, close, sql, text),
    do: quoted(rest, open, close, sql, [text, c])

  defp quoted(<<>>, open, _close, sql, _text),
    do: raise(ArgumentError, "unterminated #{<<open>>} in: #{sql}")

  # Splits off the longest run of characters at the front that keep?
  defp take_while(input, keep?, length) do
    case input do
      <<_::binary-size(length), c::utf8, _::binary>> ->
        if keep?.(c),
          do: take_while(input, keep?, length + byte_size(<<c::utf8>>)),
          else: split(input, length)

      _ ->
        split(input, length)
    end
  end

  defp split(input, length) do
    <<taken::binary-size(length), rest::binary>> = input
    {taken, rest}
  end

  defp starts_with_digit?(<<c::utf8, _::binary>>), do: digit?(c)
  defp starts_with_digit?(_), do: false

  # The same character classes as Java's Character.isWhitespace, isDigit and isLetter.
  defp whitespace?(c) when c in [?\s, ?\t, ?\n, ?\v, ?\f, ?\r] or c in 0x1C..0x1F, do: true
  defp whitespace?(c) when c < 128 or c in [0xA0, 0x2007, 0x202F], do: false
  defp whitespace?(c), do: String.match?(<<c::utf8>>, ~r/\A[\p{Zs}\p{Zl}\p{Zp}]\z/u)

  defp digit?(c) when c in ?0..?9, do: true
  defp digit?(c) when c < 128, do: false
  defp digit?(c), do: String.match?(<<c::utf8>>, ~r/\A\p{Nd}\z/u)

  defp letter?(c) when c in ?a..?z or c in ?A..?Z, do: true
  defp letter?(c) when c < 128, do: false
  defp letter?(c), do: String.match?(<<c::utf8>>, ~r/\A\p{L}\z/u)

  defp letter_or_digit?(c), do: letter?(c) or digit?(c)

  # Each parsing function takes the remaining tokens, and returns what it
  # parsed along with the tokens after it.

  defp select(tokens) do
    tokens = expect(tokens, "SELECT")
    {columns, tokens} = comma_separated(tokens, &result_column/1)
    tokens = expect(tokens, "FROM")
    {table, tokens} = name(tokens)
    {where, tokens} = optional(tokens, "WHERE", &expression/1)
    {limit, tokens} = optional(tokens, "LIMIT", &limit/1)
    {%Select{columns: columns, table: table, where: where, limit: limit}, tokens}
  end

  defp limit(tokens) do
    {text, tokens} = expect_kind(tokens, :number)

    case Integer.parse(text) do
      {limit, ""} when limit <= @max_integer -> {limit, tokens}
      _ -> raise ArgumentError, ~s(For input string: "#{text}")
    end
  end

  defp result_column([token, next | rest] = tokens) do
    cond do
      is?(token, "*") ->
        {:star, [next | rest]}

      is?(token, "COUNT") and is?(next, "(") ->
        {:count_star, rest |> expect("*") |> expect(")")}

      true ->
        {column, tokens} = expression(tokens)

        case accept(tokens, "AS") do
          # Aliases don't show up in the output, so there's nothing to keep.
          {:ok, tokens} -> {column, tokens |> name() |> elem(1)}
          :error -> {column, tokens}
        end
    end
  end

  defp result_column(tokens), do: expression(tokens)

  # Precedence, loosest first: OR, AND, comparisons.

  defp expression(tokens), do: chain(tokens, "OR", &conjunction/1)
  defp conjunction(tokens), do: chain(tokens, "AND", &comparison/1)

  # operand, then any number of "operator operand". a OR b OR c is (a OR b) OR c.
  defp chain(tokens, operator, operand) do
    {left, tokens} = operand.(tokens)
    chain_rest(left, tokens, operator, operand)
  end

  defp chain_rest(left, tokens, operator, operand) do
    case accept(tokens, operator) do
      {:ok, tokens} ->
        {right, tokens} = operand.(tokens)
        chain_rest({:binary, operator, left, right}, tokens, operator, operand)

      :error ->
        {left, tokens}
    end
  end

  @comparisons %{
    "=" => "=",
    "==" => "=",
    "!=" => "!=",
    "<>" => "!=",
    "<=" => "<=",
    ">=" => ">=",
    "<" => "<",
    ">" => ">"
  }

  defp comparison(tokens) do
    {left, tokens} = primary(tokens)

    case tokens do
      [{:symbol, operator} | rest] when is_map_key(@comparisons, operator) ->
        {right, rest} = primary(rest)
        {{:binary, Map.fetch!(@comparisons, operator), left, right}, rest}

      _ ->
        {left, tokens}
    end
  end

  defp primary([token | rest] = tokens) do
    case token do
      {:string, text} ->
        {{:literal, text}, rest}

      {:number, text} ->
        {{:literal, number(text)}, rest}

      _ ->
        cond do
          is?(token, "(") ->
            {inner, rest} = expression(rest)
            {inner, expect(rest, ")")}

          is?(token, "-") ->
            {text, rest} = expect_kind(rest, :number)
            {{:literal, -number(text)}, rest}

          is?(token, "NULL") ->
            {{:literal, nil}, rest}

          true ->
            {column, tokens} = name(tokens)

            case accept(tokens, ".") do
              # table.column: there's only ever one table, so drop its name.
              {:ok, tokens} ->
                {column, tokens} = name(tokens)
                {{:column, column}, tokens}

              :error ->
                {{:column, column}, tokens}
            end
        end
    end
  end

  defp number(text) do
    Values.parse_number(text) || raise(ArgumentError, ~s(For input string: "#{text}"))
  end

  # CREATE TABLE name (column type constraints..., table constraints...)
  # Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
  defp create_table(tokens) do
    tokens =
      tokens
      |> expect("CREATE")
      |> skip_one_of(["TEMP", "TEMPORARY"])
      |> expect("TABLE")
      |> skip_if_not_exists()

    {name, tokens} = qualified_name(tokens)
    tokens = expect(tokens, "(")

    table = %{columns: [], types: [], integer_columns: [], rowid_alias: nil, primary_key: []}
    {table, tokens} = column_definitions(tokens, table)

    # Table options come after the closing bracket, as in ") WITHOUT ROWID, STRICT".
    create_table =
      if without_rowid?(expect(tokens, ")")) do
        primary_key =
          Enum.map(table.primary_key, fn column ->
            Enum.find_index(table.columns, &(String.downcase(&1) == String.downcase(column)))
          end)

        # There's no rowid for an INTEGER PRIMARY KEY to stand in for.
        %CreateTable{name: name, columns: table.columns, types: table.types, primary_key: primary_key}
      else
        %CreateTable{
          name: name,
          columns: table.columns,
          types: table.types,
          rowid_alias: table.rowid_alias
        }
      end

    {create_table, tokens}
  end

  defp column_definitions(tokens, table) do
    {definition, tokens} = definition_tokens(tokens, 0, [])
    table = add_definition(table, definition)

    case accept(tokens, ",") do
      {:ok, tokens} -> column_definitions(tokens, table)
      :error -> {table, tokens}
    end
  end

  @table_constraints ~w(CONSTRAINT PRIMARY UNIQUE CHECK FOREIGN)

  defp add_definition(table, [first | rest] = definition) do
    if Enum.any?(@table_constraints, &is?(first, &1)) do
      table = %{table | primary_key: key_columns(definition) || table.primary_key}

      # A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
      with true <- is?(first, "PRIMARY"),
           [_, _, _, {_, column}, _] <- definition,
           true <- column in table.integer_columns do
        %{table | rowid_alias: Enum.find_index(table.columns, &(&1 == column))}
      else
        _ -> table
      end
    else
      {_, name} = first
      integer_type = starts_with?(rest, "INTEGER")

      table = %{
        table
        | columns: table.columns ++ [name],
          types: table.types ++ [declared_type(rest)],
          integer_columns:
            if(integer_type, do: table.integer_columns ++ [name], else: table.integer_columns),
          primary_key: if(has_primary_key?(rest), do: [name], else: table.primary_key)
      }

      if integer_type and primary_key?(rest),
        do: %{table | rowid_alias: length(table.columns) - 1},
        else: table
    end
  end

  # The columns of a PRIMARY KEY (a, b, ...) table constraint, or nil for any other.
  defp key_columns(definition) do
    definition = if starts_with?(definition, "CONSTRAINT"), do: Enum.drop(definition, 2), else: definition

    with {:ok, tokens} <- accept(definition, "PRIMARY"),
         {:ok, tokens} <- accept(tokens, "KEY"),
         {:ok, tokens} <- accept(tokens, "(") do
      tokens |> comma_separated(&indexed_column/1) |> elem(0)
    else
      _ -> nil
    end
  end

  defp has_primary_key?([primary, key | rest]),
    do: (is?(primary, "PRIMARY") and is?(key, "KEY")) or has_primary_key?([key | rest])

  defp has_primary_key?(_), do: false

  defp without_rowid?([without, rowid | rest]),
    do: (is?(without, "WITHOUT") and is?(rowid, "ROWID")) or without_rowid?([rowid | rest])

  defp without_rowid?(_), do: false

  # PRIMARY KEY, but not PRIMARY KEY DESC, which doesn't make the column the rowid.
  defp primary_key?([primary, key | rest]) do
    (is?(primary, "PRIMARY") and is?(key, "KEY") and not starts_with?(rest, "DESC")) or
      primary_key?([key | rest])
  end

  defp primary_key?(_), do: false

  @column_constraints ~w(CONSTRAINT PRIMARY NOT NULL UNIQUE CHECK DEFAULT COLLATE REFERENCES GENERATED AS)

  # The words after a column's name and before its first constraint, like "VARCHAR ( 20 )".
  defp declared_type(tokens) do
    tokens
    |> Enum.take_while(fn token -> not Enum.any?(@column_constraints, &is?(token, &1)) end)
    |> Enum.map_join(" ", fn {_, text} -> text end)
  end

  # The tokens of one column or constraint definition, up to the comma or
  # bracket that ends it.
  defp definition_tokens([{:end, _} | _], _depth, _definition),
    do: raise(ArgumentError, "CREATE TABLE ended early")

  defp definition_tokens([token | rest] = tokens, depth, definition) do
    cond do
      depth == 0 and (is?(token, ",") or is?(token, ")")) ->
        if definition == [], do: raise(ArgumentError, "empty column definition")
        {Enum.reverse(definition), tokens}

      is?(token, "(") ->
        definition_tokens(rest, depth + 1, [token | definition])

      is?(token, ")") ->
        definition_tokens(rest, depth - 1, [token | definition])

      true ->
        definition_tokens(rest, depth, [token | definition])
    end
  end

  # CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...)
  defp create_index(tokens) do
    tokens =
      tokens
      |> expect("CREATE")
      |> skip_one_of(["UNIQUE"])
      |> expect("INDEX")
      |> skip_if_not_exists()

    {name, tokens} = qualified_name(tokens)
    tokens = expect(tokens, "ON")
    {table, tokens} = name(tokens)
    tokens = expect(tokens, "(")
    {columns, tokens} = comma_separated(tokens, &indexed_column/1)
    tokens = expect(tokens, ")")
    partial = starts_with?(tokens, "WHERE")
    {%CreateIndex{name: name, table: table, columns: columns, partial: partial}, tokens}
  end

  defp indexed_column(tokens) do
    {column, tokens} = name(tokens)

    tokens =
      case accept(tokens, "COLLATE") do
        {:ok, tokens} -> tokens |> name() |> elem(1)
        :error -> tokens
      end

    {column, skip_one_of(tokens, ["ASC", "DESC"])}
  end

  defp skip_if_not_exists(tokens) do
    case accept(tokens, "IF") do
      {:ok, tokens} -> tokens |> expect("NOT") |> expect("EXISTS")
      :error -> tokens
    end
  end

  # A name, possibly with a schema in front of it, as in main.apples.
  defp qualified_name(tokens) do
    {name, tokens} = name(tokens)

    case accept(tokens, ".") do
      {:ok, tokens} -> name(tokens)
      :error -> {name, tokens}
    end
  end

  defp comma_separated(tokens, parse) do
    {item, tokens} = parse.(tokens)

    case accept(tokens, ",") do
      {:ok, tokens} ->
        {items, tokens} = comma_separated(tokens, parse)
        {[item | items], tokens}

      :error ->
        {[item], tokens}
    end
  end

  # If the next token is keyword, parses what follows it. Otherwise nil.
  defp optional(tokens, keyword, parse) do
    case accept(tokens, keyword) do
      {:ok, tokens} -> parse.(tokens)
      :error -> {nil, tokens}
    end
  end

  defp is?({kind, text}, keyword) when kind in [:word, :symbol],
    do: String.downcase(text) == String.downcase(keyword)

  defp is?(_token, _keyword), do: false

  defp starts_with?([token | _], keyword), do: is?(token, keyword)
  defp starts_with?([], _keyword), do: false

  defp accept([token | rest], text) do
    if is?(token, text), do: {:ok, rest}, else: :error
  end

  defp skip_one_of([token | rest] = tokens, keywords) do
    if Enum.any?(keywords, &is?(token, &1)), do: rest, else: tokens
  end

  defp expect(tokens, text) do
    case accept(tokens, text) do
      {:ok, tokens} -> tokens
      :error -> fail(tokens, "expected #{String.upcase(text)}")
    end
  end

  defp expect_kind([{kind, text} | rest], kind), do: {text, rest}
  defp expect_kind(tokens, kind), do: fail(tokens, "expected a #{kind}")

  defp name([{kind, text} | rest]) when kind in [:word, :quoted, :string], do: {text, rest}
  defp name(tokens), do: fail(tokens, "expected a name")

  defp finish(tokens) do
    case skip_one_of(tokens, [";"]) do
      [{:end, _}] -> :ok
      tokens -> fail(tokens, "unexpected text")
    end
  end

  defp fail([token | _], message) do
    near =
      case token do
        {:end, _} -> "the end"
        {_, text} -> ~s("#{text}")
      end

    raise ArgumentError, "#{message} near #{near}"
  end
end
