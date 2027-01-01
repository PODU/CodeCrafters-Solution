defmodule Lox.Scanner do
  @moduledoc """
  Splits source text into tokens. Bad characters are reported and skipped, so
  scanning always reaches the end. Works directly on the UTF-8 binary; text
  inside strings and comments passes through untouched.
  """
  alias Lox.{Numbers, Reporter, Token}

  @keywords %{
    "and" => :AND,
    "class" => :CLASS,
    "else" => :ELSE,
    "false" => :FALSE,
    "for" => :FOR,
    "fun" => :FUN,
    "if" => :IF,
    "nil" => :NIL,
    "or" => :OR,
    "print" => :PRINT,
    "return" => :RETURN,
    "super" => :SUPER,
    "this" => :THIS,
    "true" => :TRUE,
    "var" => :VAR,
    "while" => :WHILE
  }

  @two_char [
    {"!=", :BANG_EQUAL},
    {"==", :EQUAL_EQUAL},
    {"<=", :LESS_EQUAL},
    {">=", :GREATER_EQUAL}
  ]

  @one_char [
    {"(", :LEFT_PAREN},
    {")", :RIGHT_PAREN},
    {"{", :LEFT_BRACE},
    {"}", :RIGHT_BRACE},
    {",", :COMMA},
    {".", :DOT},
    {"-", :MINUS},
    {"+", :PLUS},
    {";", :SEMICOLON},
    {"*", :STAR},
    {"!", :BANG},
    {"=", :EQUAL},
    {"<", :LESS},
    {">", :GREATER},
    {"/", :SLASH}
  ]

  @doc "The tokens, ending with EOF."
  def scan(source) when is_binary(source), do: scan(source, 1, [])

  defp scan(<<>>, line, acc) do
    Enum.reverse([%Token{type: :EOF, lexeme: "", literal: nil, line: line} | acc])
  end

  # A comment runs to the end of the line (the newline itself is scanned next).
  defp scan(<<"//", rest::binary>>, line, acc), do: scan(skip_comment(rest), line, acc)

  for {text, type} <- @two_char do
    defp scan(<<unquote(text), rest::binary>>, line, acc),
      do: scan(rest, line, [simple(unquote(type), unquote(text), line) | acc])
  end

  for {text, type} <- @one_char do
    defp scan(<<unquote(text), rest::binary>>, line, acc),
      do: scan(rest, line, [simple(unquote(type), unquote(text), line) | acc])
  end

  defp scan(<<c, rest::binary>>, line, acc) when c in [?\s, ?\r, ?\t], do: scan(rest, line, acc)
  defp scan(<<?\n, rest::binary>>, line, acc), do: scan(rest, line + 1, acc)
  defp scan(<<?", rest::binary>>, line, acc), do: string(rest, line, acc)

  defp scan(<<c, _::binary>> = source, line, acc) when c in ?0..?9, do: number(source, line, acc)

  defp scan(<<c, _::binary>> = source, line, acc) when c in ?a..?z or c in ?A..?Z or c == ?_,
    do: identifier(source, line, acc)

  defp scan(<<c::utf8, rest::binary>>, line, acc) do
    Reporter.error(line, "Unexpected character: " <> <<c::utf8>>)
    scan(rest, line, acc)
  end

  # A byte that isn't valid UTF-8.
  defp scan(<<c, rest::binary>>, line, acc) do
    Reporter.error(line, "Unexpected character: " <> <<c>>)
    scan(rest, line, acc)
  end

  defp skip_comment(<<?\n, _::binary>> = rest), do: rest
  defp skip_comment(<<_, rest::binary>>), do: skip_comment(rest)
  defp skip_comment(<<>>), do: <<>>

  # Strings may span lines; the token gets the line the string ends on.
  defp string(rest, line, acc) do
    case :binary.match(rest, "\"") do
      :nomatch ->
        line = line + count_newlines(rest)
        Reporter.error(line, "Unterminated string.")
        scan(<<>>, line, acc)

      {position, 1} ->
        content = binary_part(rest, 0, position)
        remaining = binary_part(rest, position + 1, byte_size(rest) - position - 1)
        line = line + count_newlines(content)
        token = %Token{type: :STRING, lexeme: "\"" <> content <> "\"", literal: content, line: line}
        scan(remaining, line, [token | acc])
    end
  end

  # A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
  defp number(source, line, acc) do
    {whole, rest} = take_while(source, &digit?/1)

    {lexeme, rest} =
      case rest do
        <<?., d, _::binary>> when d in ?0..?9 ->
          {fraction, after_fraction} = take_while(binary_part(rest, 1, byte_size(rest) - 1), &digit?/1)
          {whole <> "." <> fraction, after_fraction}

        _ ->
          {whole, rest}
      end

    token = %Token{type: :NUMBER, lexeme: lexeme, literal: Numbers.parse(lexeme), line: line}
    scan(rest, line, [token | acc])
  end

  defp identifier(source, line, acc) do
    {text, rest} = take_while(source, &(alpha?(&1) or digit?(&1)))
    type = Map.get(@keywords, text, :IDENTIFIER)
    scan(rest, line, [simple(type, text, line) | acc])
  end

  defp simple(type, lexeme, line), do: %Token{type: type, lexeme: lexeme, literal: nil, line: line}

  defp digit?(c), do: c in ?0..?9
  defp alpha?(c), do: c in ?a..?z or c in ?A..?Z or c == ?_

  # Splits off the longest prefix of bytes satisfying pred.
  defp take_while(binary, pred), do: take_while(binary, pred, 0)

  defp take_while(binary, pred, n) do
    case binary do
      <<_::binary-size(n), c, _::binary>> ->
        if pred.(c), do: take_while(binary, pred, n + 1), else: split_at(binary, n)

      _ ->
        split_at(binary, n)
    end
  end

  defp split_at(binary, n), do: {binary_part(binary, 0, n), binary_part(binary, n, byte_size(binary) - n)}

  defp count_newlines(text), do: length(:binary.matches(text, "\n"))
end
