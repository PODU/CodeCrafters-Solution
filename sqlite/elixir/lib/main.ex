defmodule Main do
  @moduledoc "The escript entry point: `./your_program.sh <database path> <command>`."

  def main([path, command | _]) do
    database = Database.open(path)

    try do
      # Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
      IO.write(run(database, String.trim(command)))
    after
      Database.close(database)
    end
  rescue
    e in [Query.Error, Database.Error, ArgumentError] ->
      IO.puts(:stderr, "Error: #{Exception.message(e)}")
      System.halt(1)
  end

  def main(_) do
    IO.puts(:stderr, "usage: ./your_program.sh <database path> <command>")
    System.halt(1)
  end

  defp run(database, ".dbinfo") do
    tables = database |> Database.schema() |> Enum.count(&(&1.type == "table"))
    "database page size: #{database.page_size}\nnumber of tables: #{tables}\n"
  end

  # Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables.
  defp run(database, ".tables") do
    names =
      database
      |> Database.schema()
      |> Enum.filter(&(&1.type == "table" and not String.starts_with?(&1.name, "sqlite_")))
      |> Enum.map(& &1.name)
      |> Enum.sort()

    [Enum.join(names, " "), ?\n]
  end

  defp run(_database, "." <> _ = command), do: raise(Query.Error, "unknown command: #{command}")
  defp run(database, sql), do: Query.run(database, Sql.parse_select(sql))
end
