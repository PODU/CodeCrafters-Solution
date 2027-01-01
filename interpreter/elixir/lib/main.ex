defmodule CLI do
  @moduledoc """
  The command line: `<program> tokenize|parse|evaluate|run <file>`.

  Exit codes are those of the book's jlox (from sysexits.h): 65 for a
  lexical, syntax or resolver error, 70 for a runtime error.
  """
  alias Lox.{AstPrinter, Interpreter, Numbers, Output, Parser, Reporter, Resolver, Scanner}
  import Lox.Numbers, only: [is_lox_number: 1]

  @syntax_error 65
  @runtime_error 70

  def main(args) do
    # Output goes out as raw UTF-8 bytes through IO.binwrite; with the devices
    # in latin1 mode those bytes pass through unconverted.
    :io.setopts(:standard_io, encoding: :latin1)
    :io.setopts(:standard_error, encoding: :latin1)

    code =
      case args do
        [command, filename | _] ->
          run_command(command, filename)

        _ ->
          IO.binwrite(:stderr, "Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>\n")
          1
      end

    # Everything printed so far goes out before the exit.
    Output.flush()
    System.halt(code)
  end

  defp run_command(command, filename) do
    case File.read(filename) do
      {:ok, source} ->
        Reporter.reset()
        dispatch(command, source)

      {:error, _reason} ->
        IO.binwrite(:stderr, "Error reading file: " <> filename <> "\n")
        1
    end
  end

  defp dispatch("tokenize", source), do: tokenize(source)
  defp dispatch("parse", source), do: parse(source)
  defp dispatch("evaluate", source), do: evaluate(source)
  defp dispatch("run", source), do: run(source)

  defp dispatch(command, _source) do
    IO.binwrite(:stderr, "Unknown command: " <> command <> "\n")
    1
  end

  defp tokenize(source) do
    for token <- Scanner.scan(source) do
      Output.print(Atom.to_string(token.type) <> " " <> token.lexeme <> " " <> describe_literal(token.literal))
    end

    if Reporter.had_error?(), do: @syntax_error, else: 0
  end

  defp describe_literal(nil), do: "null"
  defp describe_literal(text) when is_binary(text), do: text
  defp describe_literal(number), do: Numbers.literal(number)

  defp parse(source) do
    expr = source |> Scanner.scan() |> Parser.parse_expression()

    if Reporter.had_error?() do
      @syntax_error
    else
      Output.print(AstPrinter.print(expr))
      0
    end
  end

  defp evaluate(source) do
    expr = source |> Scanner.scan() |> Parser.parse_expression()

    if Reporter.had_error?() do
      @syntax_error
    else
      globals = Interpreter.new_globals()

      try do
        value = Interpreter.evaluate(expr, globals)
        # The result is printed the way Go's %v would, unlike print.
        text = if is_lox_number(value), do: Numbers.compact(value), else: Interpreter.stringify(value)
        Output.print(text)
        0
      catch
        {:lox_runtime_error, line, message} ->
          Reporter.runtime_error(message, line)
          @runtime_error
      end
    end
  end

  defp run(source) do
    program = source |> Scanner.scan() |> Parser.parse_program()

    if Reporter.had_error?() do
      @syntax_error
    else
      globals = Interpreter.new_globals()
      Resolver.resolve(program)

      if Reporter.had_error?() do
        @syntax_error
      else
        try do
          Interpreter.execute_program(program, globals)
          0
        catch
          {:lox_runtime_error, line, message} ->
            Reporter.runtime_error(message, line)
            @runtime_error
        end
      end
    end
  end
end
