defmodule Lox.Reporter do
  @moduledoc """
  Prints compile and runtime errors in the format the tests expect, and
  remembers (in the process dictionary) whether there were any.
  """
  alias Lox.Token

  def reset, do: Process.put(:lox_had_error, false)

  def had_error?, do: Process.get(:lox_had_error, false)

  def error(line, message) when is_integer(line), do: report(line, "", message)

  def error(%Token{type: :EOF, line: line}, message), do: report(line, " at end", message)

  def error(%Token{line: line, lexeme: lexeme}, message),
    do: report(line, " at '" <> lexeme <> "'", message)

  def runtime_error(message, line) do
    IO.binwrite(:stderr, message <> "\n[line " <> Integer.to_string(line) <> "]\n")
  end

  defp report(line, where, message) do
    IO.binwrite(:stderr, "[line " <> Integer.to_string(line) <> "] Error" <> where <> ": " <> message <> "\n")
    Process.put(:lox_had_error, true)
    :ok
  end
end
