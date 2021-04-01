# frozen_string_literal: true

require "strscan"

# A small hand-written SQL parser. It knows SELECT ... FROM ... WHERE ... LIMIT,
# plus enough of CREATE TABLE, CREATE INDEX and CREATE VIEW to read the schema.
class Sql
  # The SQL couldn't be parsed. offset is where in sql the problem is, in
  # bytes, if that's known.
  class Error < StandardError
    attr_reader :sql, :offset

    def initialize(message, sql = nil, offset = nil)
      super(message)
      @sql = sql
      @offset = offset
    end
  end

  # offset is where the name starts in the SQL, for error messages.
  Column = Data.define(:name, :offset) do
    def initialize(name:, offset: nil) = super
  end
  Literal = Data.define(:value)
  Binary = Data.define(:operator, :left, :right)
  Function = Data.define(:name, :arguments, :offset)
  CountStar = Data.define
  Star = Data.define

  # aliases has an entry for each column: its AS name, or nil.
  Select = Data.define(:columns, :aliases, :table, :where, :limit)

  # The columns of a table, in the order they're stored, with their declared
  # types ("" if none). rowid_alias is the INTEGER PRIMARY KEY column, or nil.
  # That column is stored as NULL, because its real value is the rowid.
  # primary_key lists the PRIMARY KEY columns, in key order.
  CreateTable = Data.define(:name, :columns, :types, :rowid_alias, :primary_key, :without_rowid) do
    # https://www.sqlite.org/datatype3.html#determination_of_column_affinity
    # Returns :integer, :text, :blob, :real or :numeric.
    def affinity(column)
      type = types[column].upcase
      return :integer if type.include?("INT")
      return :text if %w[CHAR CLOB TEXT].any? { |word| type.include?(word) }
      return :blob if type.include?("BLOB") || type.empty?
      return :real if %w[REAL FLOA DOUB].any? { |word| type.include?(word) }

      :numeric
    end

    # SQLite stores a whole-number REAL as an integer to save space, and
    # turns it back into a REAL when reading.
    def real?(column) = affinity(column) == :real

    # A WITHOUT ROWID table is stored as an index b-tree, whose records hold
    # the primary key columns first, then the rest in table order. This puts
    # such a record's values back in table order.
    def table_values(record)
      return record unless without_rowid

      key = primary_key.map { |name| columns.index { |column| column.casecmp?(name) } }
      order = key + (0...columns.size).reject { |column| key.include?(column) }
      values = Array.new(columns.size)
      record.each_with_index { |value, i| values[order[i]] = value if order[i] }
      values
    end
  end

  # partial means the index has a WHERE clause of its own, so it only covers some rows.
  # collations has an entry for each column: its COLLATE name, or nil.
  CreateIndex = Data.define(:name, :table, :columns, :collations, :partial)

  # kind is :word (a keyword or a bare name), :quoted (a name in "", `` or []
  # quotes), :string, :number, :symbol or :end. offset is where it starts in
  # the SQL, in bytes, and source is how it's written there, quotes and all.
  Token = Data.define(:kind, :text, :offset, :source) do
    def matches?(keyword) = (kind == :word || kind == :symbol) && text.casecmp?(keyword)

    def name? = kind == :word || kind == :quoted
  end

  def tokenize(sql)
    scanner = StringScanner.new(sql)
    tokens = []
    until scanner.eos?
      next if scanner.skip(/\s+/) || scanner.skip(/--[^\n]*/)

      offset = scanner.pos
      if (open = scanner.scan(/['"`\[]/))
        kind = open == "'" ? :string : :quoted
        text = quoted_text(scanner, open, sql, offset)
      elsif (text = scanner.scan(/\.?\d[[:alnum:].]*/))
        kind = :number
      elsif (text = scanner.scan(/[[:alpha:]_][[:alnum:]_$]*/))
        kind = :word
      else
        kind = :symbol
        text = scanner.scan(/<=|>=|<>|!=|==|./m)
      end
      tokens << Token.new(kind, text, offset, sql.byteslice(offset...scanner.pos))
    end
    tokens << Token.new(:end, "", nil, "")
  end

  # The text up to the closing quote. A doubled quote stands for one quote character.
  def quoted_text(scanner, open, sql, offset)
    close = open == "[" ? "]" : open
    text = +""
    loop do
      chunk = scanner.scan_until(/#{Regexp.escape(close)}/)
      raise Error.new("unrecognized token: \"#{sql.byteslice(offset..)}\"", sql, offset) if chunk.nil?

      text << chunk[0...-1]
      break if close == "]" || !scanner.skip(close)

      text << close
    end
    text
  end
  private :tokenize, :quoted_text

  def self.parse_select(sql)
    parser = new(sql)
    select = parser.select_statement
    parser.finish
    select
  end

  def self.parse_create_table(sql) = new(sql).create_table_statement

  def self.parse_create_index(sql) = new(sql).create_index_statement

  # The SELECT a view stands for.
  def self.parse_create_view(sql)
    parser = new(sql)
    select = parser.create_view_statement
    parser.finish
    select
  end

  private_class_method :new

  def initialize(sql)
    @sql = sql
    @tokens = tokenize(sql)
    @position = 0
  end

  def select_statement
    expect("SELECT")
    columns = []
    aliases = []
    loop do
      column, name = result_column
      columns << column
      aliases << name
      break unless accept(",")
    end
    expect("FROM")
    table = identifier

    where = expression if accept("WHERE")
    limit = whole_number if accept("LIMIT")
    Select.new(columns, aliases, table, where, limit)
  end

  # CREATE [TEMP] VIEW [IF NOT EXISTS] name AS SELECT ...
  # A list of column names after the view's name isn't supported.
  def create_view_statement
    expect("CREATE")
    accept("TEMP") || accept("TEMPORARY")
    expect("VIEW")
    skip_if_not_exists
    qualified_name
    expect("AS")
    select_statement
  end

  # CREATE TABLE name (column type constraints..., table constraints...)
  # Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
  def create_table_statement
    expect("CREATE")
    accept("TEMP") || accept("TEMPORARY")
    expect("TABLE")
    skip_if_not_exists
    table_name = qualified_name
    expect("(")

    columns = []
    types = []
    rowid_alias = nil
    primary_key = []
    integer_columns = []
    loop do
      definition = definition_tokens
      first = definition.first
      if TABLE_CONSTRAINTS.any? { |keyword| first.matches?(keyword) }
        # A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
        if first.matches?("PRIMARY")
          primary_key = key_columns(definition)
          rowid_alias = columns.index(primary_key.first) if definition.size == 5 &&
                                                            integer_columns.include?(primary_key.first)
        end
      else
        columns << first.text
        types << declared_type(definition)
        integer_type = definition.size > 1 && definition[1].matches?("INTEGER")
        integer_columns << first.text if integer_type
        (1...(definition.size - 1)).each do |i|
          next unless definition[i].matches?("PRIMARY") && definition[i + 1].matches?("KEY")

          primary_key = [first.text]
          rowid_alias = columns.size - 1 if integer_type && !definition[i + 2]&.matches?("DESC")
        end
      end
      break unless accept(",")
    end
    expect(")")

    # Table options: WITHOUT ROWID and STRICT, separated by commas.
    without_rowid = false
    loop do
      if accept("WITHOUT")
        expect("ROWID")
        without_rowid = true
      else
        accept("STRICT")
      end
      break unless accept(",")
    end
    # Without a rowid, an INTEGER PRIMARY KEY is an ordinary column.
    rowid_alias = nil if without_rowid
    CreateTable.new(table_name, columns, types, rowid_alias, primary_key, without_rowid)
  end

  # CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...)
  def create_index_statement
    expect("CREATE")
    accept("UNIQUE")
    expect("INDEX")
    skip_if_not_exists
    index_name = qualified_name
    expect("ON")
    table = identifier
    expect("(")
    columns = []
    collations = []
    loop do
      columns << identifier
      collations << (identifier if accept("COLLATE"))
      accept("ASC") || accept("DESC")
      break unless accept(",")
    end
    expect(")")
    CreateIndex.new(index_name, table, columns, collations, accept("WHERE"))
  end

  def finish
    accept(";")
    raise error if peek.kind != :end
  end

  private

  # A result column and its alias, if it has one.
  def result_column
    return [Star.new, nil] if accept("*")

    if peek.matches?("COUNT") && @tokens[@position + 1].matches?("(") && @tokens[@position + 2].matches?("*")
      @position += 3
      expect(")")
      return [CountStar.new, nil]
    end
    column = expression
    [column, (identifier if accept("AS"))]
  end

  # The column names in a table constraint like PRIMARY KEY (a COLLATE x DESC, b).
  def key_columns(definition)
    open = definition.index { |token| token.matches?("(") }
    return [] if open.nil?

    names = []
    expect_name = true
    definition.drop(open + 1).each do |token|
      break if token.matches?(")")

      names << token.text if expect_name
      expect_name = token.matches?(",")
    end
    names
  end

  # Precedence, loosest first: OR, AND, comparisons.

  def expression
    left = and_expression
    left = Binary.new("OR", left, and_expression) while accept("OR")
    left
  end

  def and_expression
    left = comparison
    left = Binary.new("AND", left, comparison) while accept("AND")
    left
  end

  OPERATORS = {
    "=" => "=", "==" => "=", "!=" => "!=", "<>" => "!=",
    "<=" => "<=", ">=" => ">=", "<" => "<", ">" => ">"
  }.freeze

  # Keywords that can't be a bare column name, as in "SELECT FROM t".
  RESERVED = %w[SELECT FROM WHERE LIMIT AND OR NOT IS AS ORDER GROUP BY].freeze

  def comparison
    left = primary
    # a IS b is like a = b, except that NULL IS NULL is true rather than unknown.
    return Binary.new(accept("NOT") ? "IS NOT" : "IS", left, primary) if accept("IS")

    operator = OPERATORS[peek.text] if peek.kind == :symbol
    return left if operator.nil?

    @position += 1
    Binary.new(operator, left, primary)
  end

  def primary
    token = peek
    if accept("(")
      inner = expression
      expect(")")
      return inner
    end
    return Literal.new(-number) if accept("-")
    return Literal.new(number) if token.kind == :number

    if token.kind == :string
      @position += 1
      return Literal.new(token.text)
    end
    return Literal.new(nil) if accept("NULL")
    return function_call if token.kind == :word && @tokens[@position + 1].matches?("(")
    raise error if RESERVED.any? { |keyword| token.matches?(keyword) }

    column = identifier
    column = identifier if accept(".") # table.column: there's only ever one table, so drop its name
    Column.new(column, token.offset)
  end

  # name(argument, ...)
  def function_call
    token = peek
    @position += 2 # the name and the bracket
    arguments = []
    unless accept(")")
      arguments << expression
      arguments << expression while accept(",")
      expect(")")
    end
    Function.new(token.text, arguments, token.offset)
  end

  # Reads a number token as an Integer, or as a Float if it has a point or an exponent.
  def number
    text = peek.text
    raise error if peek.kind != :number

    value = text.match?(/\A\d+\z/) ? Integer(text, 10) : Float(text, exception: false)
    raise error if value.nil?

    @position += 1
    value
  end

  def whole_number
    raise error unless peek.kind == :number && peek.text.match?(/\A\d+\z/)

    Integer(expect_kind(:number).text, 10)
  end

  TABLE_CONSTRAINTS = %w[CONSTRAINT PRIMARY UNIQUE CHECK FOREIGN].freeze

  COLUMN_CONSTRAINTS = %w[CONSTRAINT PRIMARY NOT NULL UNIQUE CHECK DEFAULT
                          COLLATE REFERENCES GENERATED AS].freeze

  # The words after a column's name and before its first constraint, like "VARCHAR ( 20 )".
  def declared_type(definition)
    definition.drop(1)
              .take_while { |token| COLUMN_CONSTRAINTS.none? { |keyword| token.matches?(keyword) } }
              .map(&:text)
              .join(" ")
  end

  # The tokens of one column or constraint definition, up to the comma or bracket that ends it.
  def definition_tokens
    definition = []
    depth = 0
    loop do
      token = peek
      raise Error, "CREATE TABLE ended early" if token.kind == :end
      if depth.zero? && (token.matches?(",") || token.matches?(")"))
        raise Error, "empty column definition" if definition.empty?

        return definition
      end

      depth += 1 if token.matches?("(")
      depth -= 1 if token.matches?(")")
      definition << token
      @position += 1
    end
  end

  def skip_if_not_exists
    return unless accept("IF")

    expect("NOT")
    expect("EXISTS")
  end

  # A name, possibly with a schema in front of it, as in main.apples.
  def qualified_name
    name = identifier
    name = identifier if accept(".")
    name
  end

  def peek = @tokens[@position]

  def accept(text)
    return false unless peek.matches?(text)

    @position += 1
    true
  end

  def expect(text)
    raise error unless accept(text)
  end

  def expect_kind(kind)
    token = peek
    raise error if token.kind != kind

    @position += 1
    token
  end

  def identifier
    token = peek
    raise error unless token.name? || token.kind == :string

    @position += 1
    token.text
  end

  # A syntax error at the next token, worded the way SQLite words it.
  def error
    token = peek
    return Error.new("incomplete input", @sql) if token.kind == :end

    Error.new("near \"#{token.source}\": syntax error", @sql, token.offset)
  end
end
