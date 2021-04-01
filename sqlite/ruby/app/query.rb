# frozen_string_literal: true

require_relative "btree"
require_relative "records"
require_relative "sql"
require_relative "values"

# Runs a SELECT against one table or view, using an index when the WHERE clause allows it.
class Query
  # Raised for mistakes in the query itself, like a table that doesn't exist.
  # offset is where in the SQL the mistake is, in bytes, if that's known.
  class Error < StandardError
    attr_reader :offset

    def initialize(message, offset = nil)
      super(message)
      @offset = offset
    end
  end

  ROWID_NAMES = %w[rowid oid _rowid_].freeze
  # A view can be defined in terms of another view, but not forever.
  MAX_VIEW_DEPTH = 32

  # One decoded row, with the INTEGER PRIMARY KEY column filled in from the rowid.
  Row = Data.define(:rowid, :values, :definition) do
    def self.index_of(definition, name) = definition.columns.index { |column| column.casecmp?(name) }

    def [](name)
      index = self.class.index_of(definition, name)
      # No index means rowid, oid or _rowid_: check_columns already made sure of that.
      return rowid if index.nil? || index == definition.rowid_alias

      # Rows written before an ALTER TABLE ADD COLUMN are short the new columns, so this can be nil.
      value = values[index]
      value.is_a?(Integer) && definition.real?(index) ? value.to_f : value
    end
  end
  private_constant :Row

  def initialize(database)
    @database = database
    @btree = BTree.new(database)
  end

  def run(select, out)
    schema = @database.schema
    table = nil
    (MAX_VIEW_DEPTH + 1).times do
      table = schema.find { |entry| %w[table view].include?(entry.type) && entry.table_name.casecmp?(select.table) }
      raise Error, "no such table: #{select.table}" if table.nil?
      break if table.type == "table"

      select = through_view(select, Sql.parse_create_view(table.sql))
    end
    raise Error, "too many levels of views" if table.type != "table"

    definition = Sql.parse_create_table(table.sql)

    columns = expand_star(select.columns, definition)
    columns.each { |column| check_columns(column, definition) }
    check_columns(select.where, definition) if select.where

    # COUNT(*) on its own: no need to look at the rows themselves.
    counting = columns.any?(Sql::CountStar)
    raise Error, "COUNT(*) can't be mixed with other columns here" if counting && columns.size > 1
    # LIMIT applies to the result rows, and COUNT(*) gives just the one.
    if counting && select.where.nil?
      out.write("#{@btree.count_rows(table.root_page)}\n") unless select.limit&.zero?
      return
    end

    count = 0
    output = +""
    for_each_candidate(schema, table, definition, select.where) do |row|
      break if !counting && select.limit && count >= select.limit
      next if select.where && !truthy?(evaluate(select.where, row))

      count += 1
      output << columns.map { |column| Values.format(evaluate(column, row)) }.join("|") << "\n" unless counting
    end
    output = "#{count}\n" if counting && !select.limit&.zero?
    out.write(output)
  end

  private

  # Rewrites a SELECT from a view as a SELECT from what the view selects
  # from. That works for views that pick plain columns of one table, with
  # no aliases, LIMIT or COUNT(*).
  def through_view(select, view)
    if view.limit || !view.aliases.all?(&:nil?) ||
       !view.columns.all? { |column| column.is_a?(Sql::Star) || column.is_a?(Sql::Column) }
      raise Error, "views other than SELECT columns FROM table WHERE ... aren't supported"
    end

    # Unless the view selects *, only the columns it selects can be used.
    unless view.columns.any?(Sql::Star)
      names = view.columns.map(&:name)
      used = select.columns + [select.where].compact
      used.each { |expr| check_view_columns(expr, names) }
    end

    columns = select.columns.flat_map { |column| column.is_a?(Sql::Star) ? view.columns : [column] }
    where = [view.where, select.where].compact.reduce { |left, right| Sql::Binary.new("AND", left, right) }
    Sql::Select.new(columns, Array.new(columns.size), view.table, where, select.limit)
  end

  def check_view_columns(expr, names)
    case expr
    in Sql::Column(name:, offset:)
      raise Error.new("no such column: #{name}", offset) unless names.any? { |known| known.casecmp?(name) }
    in Sql::Binary(left:, right:)
      check_view_columns(left, names)
      check_view_columns(right, names)
    in Sql::Function(arguments:)
      arguments.each { |argument| check_view_columns(argument, names) }
    else
      nil
    end
  end

  # Yields the rows that might match. With an index on a column the WHERE
  # clause pins to one value, that's only the rows the index points at.
  # Otherwise it's every row in the table.
  def for_each_candidate(schema, table, definition, where)
    # A WITHOUT ROWID table is an index b-tree, and its indexes point at
    # primary keys rather than rowids, so those are always scanned whole.
    if definition.without_rowid
      @btree.scan_index(table.root_page) do |payload|
        yield Row.new(nil, definition.table_values(decode(payload)), definition)
      end
      return
    end

    schema.each do |entry|
      # Indexes without SQL are SQLite's own, for UNIQUE constraints.
      next unless entry.type == "index" && entry.sql && entry.table_name.casecmp?(table.table_name)

      begin
        index = Sql.parse_create_index(entry.sql)
      rescue Sql::Error
        next # an index on an expression, which the parser doesn't follow
      end
      # An index in another collation is in a different order from what = compares.
      next if index.partial || !(index.collations.first.nil? || index.collations.first.casecmp?("BINARY"))

      key = equality_key(where, index.columns.first, definition)
      next if key.nil?

      rowids = []
      @btree.search_index(entry.root_page, key) { |rowid| rowids << rowid }
      rowids.each do |rowid|
        payload = @btree.find_row(table.root_page, rowid)
        yield Row.new(rowid, decode(payload), definition) if payload
      end
      return
    end
    @btree.scan_table(table.root_page) { |rowid, payload| yield Row.new(rowid, decode(payload), definition) }
  end

  def decode(payload) = Records.decode(payload, @database.text_encoding)

  # If every matching row must have column = some literal, returns that
  # literal, converted the way = converts it to compare with the column.
  # That holds for "column = literal" on its own, or as one side of an AND.
  def equality_key(where, column, definition)
    case where
    in Sql::Binary(operator: "AND", left:, right:)
      equality_key(left, column, definition) || equality_key(right, column, definition)
    in Sql::Binary(operator: "=", left: Sql::Column => side, right: Sql::Literal(value:))
      key_for(side, value, column, definition)
    in Sql::Binary(operator: "=", left: Sql::Literal(value:), right: Sql::Column => side)
      key_for(side, value, column, definition)
    else
      nil
    end
  end

  def key_for(side, value, column, definition)
    return nil if value.nil? || !side.name.casecmp?(column)

    Values.coerce(value, affinity_of(side, definition))
  end

  def expand_star(columns, definition)
    columns.flat_map do |column|
      column.is_a?(Sql::Star) ? definition.columns.map { |name| Sql::Column.new(name) } : [column]
    end
  end

  FUNCTIONS = { "length" => 1 }.freeze

  def check_columns(expr, definition)
    case expr
    in Sql::Column(name:, offset:)
      rowid = ROWID_NAMES.include?(name.downcase) && !definition.without_rowid
      raise Error.new("no such column: #{name}", offset) if Row.index_of(definition, name).nil? && !rowid
    in Sql::Binary(left:, right:)
      check_columns(left, definition)
      check_columns(right, definition)
    in Sql::Function(name:, arguments:, offset:)
      arity = FUNCTIONS[name.downcase]
      raise Error.new("no such function: #{name}", offset) if arity.nil?
      raise Error, "wrong number of arguments to function #{name}()" if arguments.size != arity

      arguments.each { |argument| check_columns(argument, definition) }
    else
      nil
    end
  end

  # The affinity an expression brings to a comparison: a column's own, or
  # none (nil) for anything else.
  def affinity_of(expr, definition)
    return nil unless expr.is_a?(Sql::Column)

    index = Row.index_of(definition, expr.name)
    index.nil? ? :integer : definition.affinity(index) # no index means the rowid
  end

  # Booleans come out as 1, 0 or nil (unknown), as in SQL.
  def evaluate(expr, row)
    case expr
    in Sql::Column(name:) then row[name]
    in Sql::Literal(value:) then value
    in Sql::Function(name:, arguments:) then call(name, arguments.map { |argument| evaluate(argument, row) })
    in Sql::Binary(operator: "AND", left:, right:)
      a = evaluate(left, row)
      return 0 if !a.nil? && !truthy?(a)

      b = evaluate(right, row)
      return 0 if !b.nil? && !truthy?(b)

      a.nil? || b.nil? ? nil : 1
    in Sql::Binary(operator: "OR", left:, right:)
      a = evaluate(left, row)
      return 1 if truthy?(a)

      b = evaluate(right, row)
      return 1 if truthy?(b)

      a.nil? || b.nil? ? nil : 0
    in Sql::Binary(operator:, left:, right:)
      a, b = Values.apply_comparison_affinity(evaluate(left, row), affinity_of(left, row.definition),
                                              evaluate(right, row), affinity_of(right, row.definition))
      compare(operator, a, b)
    end
  end

  def call(name, arguments)
    case name.downcase
    when "length"
      value = arguments.first
      case value
      when nil then nil
      when String then Values.blob?(value) ? value.bytesize : value.length # characters, not bytes
      else Values.format(value).length
      end
    end
  end

  def compare(operator, a, b)
    if operator == "IS" || operator == "IS NOT"
      same = a.nil? || b.nil? ? a.nil? && b.nil? : Values.compare(a, b).zero?
      return same == (operator == "IS") ? 1 : 0
    end
    return nil if a.nil? || b.nil? # anything compared with NULL is unknown

    comparison = Values.compare(a, b)
    result = case operator
             when "=" then comparison.zero?
             when "!=" then !comparison.zero?
             when "<" then comparison.negative?
             when "<=" then comparison <= 0
             when ">" then comparison.positive?
             when ">=" then comparison >= 0
             end
    result ? 1 : 0
  end

  def truthy?(value)
    case value
    when Numeric then value != 0
    when String
      number = Values.blob?(value) ? nil : Values.as_number(value)
      !number.nil? && number != 0
    else false
    end
  end
end
