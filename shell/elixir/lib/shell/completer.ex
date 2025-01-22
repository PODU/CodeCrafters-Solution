defmodule Shell.Completer do
  @moduledoc """
  Decides what pressing TAB should do. Showing the result is the line editor's job.

  Works on lists of codepoints. Returns `{word_start, {:replace, text}}` to replace
  `line[word_start, cursor)`, or `{word_start, {:choices, list}}` with what the user could
  pick from (empty when nothing matched).
  """

  alias Shell.Builtins

  @chars_to_escape String.to_charlist(" \t'\"\\$&|<>;()*?#`!")

  def complete(shell, line, cursor) do
    word = scan(Enum.take(line, cursor))
    text = List.to_string(word.text)
    command_position = word.earlier == [] and not word.after_redirection

    script =
      if command_position or word.after_redirection,
        do: nil,
        else: Map.get(shell.scripts, hd(word.earlier))

    cond do
      command_position and not String.contains?(text, "/") ->
        names = executables_starting_with(text) ++ Enum.filter(Builtins.names(), &String.starts_with?(&1, text))
        choose(word, text, "", Enum.map(names, &{&1, false}), true)

      script != nil ->
        # Scripts answer with exact text, so it goes in as is.
        candidates = run_script(shell, script, word, text, line, cursor)
        choose(word, text, "", Enum.map(candidates, &{&1, false}), false)

      true ->
        complete_filename(shell, word, text)
    end
  end

  defp executables_starting_with(prefix) do
    for dir <- Builtins.path_directories(),
        {:ok, entries} <- [File.ls(dir)],
        name <- entries,
        String.starts_with?(name, prefix),
        Builtins.executable_file?(Path.join(dir, name)),
        do: name
  end

  defp complete_filename(shell, word, text) do
    {directory_part, prefix} =
      case String.split(text, "/") |> Enum.split(-1) do
        {[], [prefix]} -> {"", prefix}
        {dirs, [prefix]} -> {Enum.join(dirs, "/") <> "/", prefix}
      end

    home = Shell.variable(shell, "HOME")

    directory =
      if String.starts_with?(directory_part, "~/") and home != nil,
        do: Path.join(home, String.slice(directory_part, 2..-1//1)),
        else: Shell.resolve(shell, if(directory_part == "", do: ".", else: directory_part))

    candidates =
      case File.ls(directory) do
        {:ok, entries} ->
          for name <- entries, String.starts_with?(name, prefix), do: {name, File.dir?(Path.join(directory, name))}

        {:error, _} ->
          []
      end

    choose(word, text, directory_part, candidates, true)
  end

  # bash's calling convention: the command, the word being completed and the word before
  # it. For `git <TAB>` the word before it is `git` itself.
  defp run_script(shell, script, word, text, line, cursor) do
    point = line |> Enum.take(cursor) |> List.to_string() |> byte_size()
    path = if String.contains?(script, "/"), do: Shell.resolve(shell, script), else: script
    env = [{"COMP_LINE", List.to_string(line)}, {"COMP_POINT", Integer.to_string(point)}]

    {output, _status} = System.cmd(path, [hd(word.earlier), text, List.last(word.earlier)], cd: shell.cwd, env: env)

    output |> String.split(["\r\n", "\n"]) |> Enum.reject(&(String.trim(&1) == ""))
  rescue
    _ in [ErlangError, ArgumentError] -> [] # a broken script is the same as no suggestions
  end

  # One match is completed in full, several are completed as far as they agree, and
  # otherwise the user has a choice to make. Candidates are {name, directory?}.
  defp choose(word, text, directory_part, candidates, escape) do
    sorted = candidates |> Enum.uniq_by(&elem(&1, 0)) |> Enum.sort()
    typed = String.slice(text, String.length(directory_part)..-1//1)

    result =
      case sorted do
        [] ->
          {:choices, []}

        [{name, dir?}] ->
          {:replace, render(directory_part <> name, escape) <> if(dir?, do: "/", else: " ")}

        _ ->
          # In sorted order the first and last names differ the most, so what they
          # share, everything in between shares too.
          {first, _} = List.first(sorted)
          {last, _} = List.last(sorted)
          common = common_prefix(first, last)

          if String.length(common) > String.length(typed) and String.starts_with?(common, typed),
            do: {:replace, render(directory_part <> common, escape)},
            else: {:choices, Enum.map(sorted, fn {name, dir?} -> if dir?, do: name <> "/", else: name end)}
      end

    {word.start, result}
  end

  defp common_prefix(a, b) do
    Enum.zip(String.codepoints(a), String.codepoints(b))
    |> Enum.take_while(fn {x, y} -> x == y end)
    |> Enum.map_join(&elem(&1, 0))
  end

  defp render(text, false), do: text

  defp render(text, true) do
    text
    |> String.to_charlist()
    |> Enum.flat_map(fn c -> if c in @chars_to_escape, do: [?\\, c], else: [c] end)
    |> List.to_string()
  end

  # Works out which word the cursor is on, reading quotes and escapes along the way.
  defp scan(chars), do: scan(chars, 0, nil, %{earlier: [], text: [], start: 0, after_redirection: false})

  defp scan([], _i, _quote, w), do: %{w | text: Enum.reverse(w.text), earlier: Enum.reverse(w.earlier)}
  defp scan([?' | rest], i, ?', w), do: scan(rest, i + 1, nil, w)
  defp scan([c | rest], i, ?', w), do: scan(rest, i + 1, ?', push(w, c))
  defp scan([?" | rest], i, ?", w), do: scan(rest, i + 1, nil, w)
  defp scan([?\\, c | rest], i, ?", w) when c in [?", ?\\, ?$, ?`], do: scan(rest, i + 2, ?", push(w, c))
  defp scan([c | rest], i, ?", w), do: scan(rest, i + 1, ?", push(w, c))
  defp scan([q | rest], i, nil, w) when q in [?', ?"], do: scan(rest, i + 1, q, w)
  defp scan([?\\, c | rest], i, nil, w), do: scan(rest, i + 2, nil, push(w, c))
  defp scan([c | rest], i, nil, w) when c in [?|, ?&], do: scan(rest, i + 1, nil, %{finish(w, i + 1) | earlier: [], after_redirection: false})
  defp scan([?> | rest], i, nil, w), do: scan(rest, i + 1, nil, %{finish(w, i + 1) | after_redirection: true})
  defp scan([c | rest], i, nil, w) when c in [?\s, ?\t, ?\n], do: scan(rest, i + 1, nil, finish(w, i + 1))
  defp scan([c | rest], i, nil, w), do: scan(rest, i + 1, nil, push(w, c))

  defp push(w, c), do: %{w | text: [c | w.text]}

  defp finish(%{text: []} = w, next), do: %{w | start: next}

  defp finish(w, next) do
    earlier = if w.after_redirection, do: w.earlier, else: [w.text |> Enum.reverse() |> List.to_string() | w.earlier]
    %{w | earlier: earlier, text: [], after_redirection: false, start: next}
  end
end
