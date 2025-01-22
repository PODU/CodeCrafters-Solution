defmodule Shell.Parser do
  @moduledoc """
  Turns a line into commands: quotes, escapes, `$VAR` expansion and the `|`, `&` and `>`
  operators, in one pass. Expansion happens here because word splitting depends on the
  quotes around a value.
  """

  defmodule Redirection do
    @moduledoc "fd is 1 for stdout and 2 for stderr."
    defstruct [:fd, :target, :append]
  end

  defmodule Command do
    @moduledoc false
    defstruct argv: [], redirections: []
  end

  defmodule State do
    @moduledoc false
    # word and the lists are kept reversed while parsing
    defstruct word: [],
              in_word: false,
              plain: true,
              argv: [],
              redirections: [],
              commands: [],
              has_content: false,
              target: nil,
              background: false
  end

  @doc "Returns {:ok, {commands, background?}} or {:error, token}."
  def parse(line, lookup) do
    run(String.to_charlist(line), %State{}, lookup)
  catch
    {:syntax_error, token} -> {:error, token}
  end

  def valid_name?([c | rest]) when c == ?_ or c in ?a..?z or c in ?A..?Z, do: Enum.all?(rest, &name_char?/1)
  def valid_name?(name) when is_binary(name), do: valid_name?(String.to_charlist(name))
  def valid_name?(_), do: false

  defp name_char?(c), do: c == ?_ or c in ?a..?z or c in ?A..?Z or c in ?0..?9
  defp space?(c), do: c in [?\s, ?\t, ?\n, ?\r, ?\f, ?\v]

  defp run([], s, _lookup) do
    s = end_word(s)
    cond do
      s.target != nil -> throw({:syntax_error, "newline"})
      s.has_content -> finish(end_command(s))
      s.commands != [] -> throw({:syntax_error, "newline"})
      true -> finish(s)
    end
  end

  defp run([?' | rest], s, lookup) do
    {quoted, after_quote} = Enum.split_while(rest, &(&1 != ?'))
    run(Enum.drop(after_quote, 1), add_text(start_quoted(s), quoted), lookup)
  end

  defp run([?" | rest], s, lookup), do: double_quoted(rest, start_quoted(s), lookup)
  defp run([?\\, c | rest], s, lookup), do: run(rest, add_char(start_quoted(s), c), lookup)
  defp run([?\\], s, lookup), do: run([], start_quoted(s), lookup)
  defp run([?$ | rest], s, lookup), do: expand(rest, s, lookup, false, &run/3)

  defp run([?| | rest], s, lookup) do
    s = end_word(s)
    if s.target != nil or not s.has_content, do: throw({:syntax_error, "|"})
    run(rest, end_command(s), lookup)
  end

  defp run([?& | rest], s, lookup) do
    s = end_word(s)
    # There's no && or mid-line &, so the only legal place is the very end.
    if s.target != nil or not s.has_content or not Enum.all?(rest, &space?/1), do: throw({:syntax_error, "&"})
    run([], %{s | background: true}, lookup)
  end

  defp run([?> | rest], s, lookup) do
    # The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
    # `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
    {fd, s} =
      if s.in_word and s.plain and s.word in [[?1], [?2]],
        do: {hd(s.word) - ?0, %{s | word: [], in_word: false}},
        else: {1, s}

    s = end_word(s)
    if s.target != nil, do: throw({:syntax_error, ">"})

    {append, rest} =
      case rest do
        [?> | more] -> {true, more}
        _ -> {false, rest}
      end

    run(rest, %{s | target: {fd, append}, has_content: true}, lookup)
  end

  defp run([?~ | rest], s, lookup) do
    stands_alone = rest == [] or hd(rest) == ?/ or space?(hd(rest))
    home = lookup.("HOME")

    if not s.in_word and stands_alone and home != nil,
      do: run(rest, add_text(start_quoted(s), String.to_charlist(home)), lookup),
      else: run(rest, add_char(start_word(s), ?~), lookup)
  end

  defp run([c | rest], s, lookup) do
    if space?(c), do: run(rest, end_word(s), lookup), else: run(rest, add_char(start_word(s), c), lookup)
  end

  defp double_quoted([], s, lookup), do: run([], s, lookup)
  defp double_quoted([?" | rest], s, lookup), do: run(rest, s, lookup)

  defp double_quoted([?\\, c | rest], s, lookup) when c in [?", ?\\, ?$, ?`, ?\n],
    do: double_quoted(rest, add_char(s, c), lookup)

  defp double_quoted([?$ | rest], s, lookup), do: expand(rest, s, lookup, true, &double_quoted/3)
  defp double_quoted([c | rest], s, lookup), do: double_quoted(rest, add_char(s, c), lookup)

  # $NAME and ${NAME}. Anything else starting with $ is just a dollar sign.
  defp expand(rest, s, lookup, quoted, continue) do
    literal = fn -> continue.(rest, add_char(if(quoted, do: s, else: start_word(s)), ?$), lookup) end

    case rest do
      [?{ | more] ->
        case Enum.split_while(more, &(&1 != ?})) do
          {name, [?} | after_name]} -> if valid_name?(name), do: substitute(name, after_name, s, lookup, quoted, continue), else: literal.()
          _ -> literal.()
        end

      _ ->
        {name, after_name} = Enum.split_while(rest, &name_char?/1)
        if valid_name?(name), do: substitute(name, after_name, s, lookup, quoted, continue), else: literal.()
    end
  end

  defp substitute(name, rest, s, lookup, quoted, continue) do
    s = %{s | plain: false, has_content: true}

    case lookup.(List.to_string(name)) do
      # an unset name adds nothing, not even an empty word
      nil ->
        continue.(rest, s, lookup)

      value when quoted ->
        continue.(rest, add_text(s, String.to_charlist(value)), lookup)

      value ->
        # Unquoted values are split on whitespace into separate words.
        split =
          Enum.reduce(String.to_charlist(value), s, fn c, acc ->
            if space?(c), do: end_word(acc), else: add_char(start_word(acc), c)
          end)

        continue.(rest, %{split | plain: false}, lookup)
    end
  end

  defp start_word(%State{in_word: true} = s), do: %{s | has_content: true}
  defp start_word(s), do: %{s | in_word: true, plain: true, has_content: true}
  defp start_quoted(s), do: %{start_word(s) | plain: false}
  defp add_char(s, c), do: %{s | word: [c | s.word]}
  defp add_text(s, text), do: %{s | word: Enum.reverse(text, s.word)}

  defp end_word(%State{in_word: false} = s), do: s

  defp end_word(s) do
    word = s.word |> Enum.reverse() |> List.to_string()
    s = %{s | word: [], in_word: false}

    case s.target do
      {fd, append} ->
        redirection = %Redirection{fd: fd, target: word, append: append}
        %{s | redirections: [redirection | s.redirections], target: nil}

      nil ->
        %{s | argv: [word | s.argv]}
    end
  end

  defp end_command(s) do
    command = %Command{argv: Enum.reverse(s.argv), redirections: Enum.reverse(s.redirections)}
    %{s | commands: [command | s.commands], argv: [], redirections: [], has_content: false}
  end

  defp finish(s), do: {:ok, {Enum.reverse(s.commands), s.background}}
end
