# frozen_string_literal: true

require_relative "database"
require_relative "query"
require_relative "sql"

def dbinfo(database, out)
  tables = database.schema.count { |entry| entry.type == "table" }
  out.write("database page size: #{database.page_size}\n")
  out.write("number of tables: #{tables}\n")
end

# Like the sqlite3 shell: tables and views, sorted, and without SQLite's own sqlite_ tables.
def tables(database, out)
  names = database.schema
                  .select { |entry| %w[table view].include?(entry.type) && !entry.name.start_with?("sqlite_") }
                  .map(&:name)
                  .sort
  out.write("#{names.join(' ')}\n")
end

# The sqlite3 shell's two lines under an error: the SQL, and a marker at
# offset (in bytes). Long SQL is cut down to the part around the marker.
def error_context(sql, offset)
  return "" if sql.nil? || offset.nil? || offset >= sql.bytesize

  sql = sql.b
  start = 0
  while offset > 50
    offset -= 1
    start += 1
    # Don't start in the middle of a UTF-8 character.
    while sql.getbyte(start) & 0xC0 == 0x80
      start += 1
      offset -= 1
    end
  end
  code = sql.byteslice(start..)
  length = code.bytesize
  if length > 78
    length = 78
    length -= 1 while length.positive? && code.getbyte(length) & 0xC0 == 0x80
  end
  code = code.byteslice(0, length).gsub(/\s/, " ").force_encoding(Encoding::UTF_8)
  marker = offset < 25 ? "#{' ' * offset}^--- error here" : "#{' ' * (offset - 14)}error here ---^"
  "\n  #{code}\n  #{marker}"
end

if ARGV.length < 2
  warn "usage: ./your_program.sh <database path> <command>"
  exit 1
end

# Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
$stdout.binmode

command = ARGV[1].encode(Encoding::UTF_8).strip
begin
  Database.open(ARGV[0]) do |database|
    case command
    when ".dbinfo" then dbinfo(database, $stdout)
    when ".tables" then tables(database, $stdout)
    else
      if command.start_with?(".")
        warn "Error: unknown command or invalid arguments:  \"#{command[1..].split.first}\". Enter \".help\" for help"
        exit 1
      end

      Query.new(database).run(Sql.parse_select(command), $stdout)
    end
  end
# Mistakes in the query come out the way the sqlite3 shell shows them.
rescue Query::Error => e
  $stdout.flush
  warn "Error: in prepare, #{e.message}#{error_context(command, e.offset)}"
  exit 1
rescue Sql::Error => e
  $stdout.flush
  warn "Error: in prepare, #{e.message}#{error_context(e.sql, e.offset)}"
  exit 1
rescue Database::Error, IOError, SystemCallError => e
  $stdout.flush
  warn "Error: #{e.message}"
  exit 1
end
