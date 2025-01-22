defmodule Shell.Terminal do
  @moduledoc """
  Raw mode through stty. Ports can't share our stdin, so stty is pointed at the
  terminal by name. Only used when stdin is a terminal; the editor runs either way.
  """

  @doc """
  The terminal's device path. Not /dev/tty: ports start in a new session, with no
  controlling terminal, so on Linux it's whatever our stdin is (/dev/pts/N).
  """
  def device do
    case :file.read_link("/proc/self/fd/0") do
      {:ok, ~c"/dev/" ++ _ = path} -> List.to_string(path)
      _ -> "/dev/tty"
    end
  end

  def interactive? do
    case :io.getopts(:standard_io) do
      opts when is_list(opts) -> Keyword.get(opts, :terminal, false) == true
      _ -> false
    end
  end

  def save, do: if(interactive?(), do: stty(["-g"]))

  # -isig hands us Ctrl-C as a plain byte, so it can clear the line while editing.
  def enter_raw_mode(nil), do: :ok
  def enter_raw_mode(_saved), do: stty(["-icanon", "-echo", "-isig", "min", "1", "time", "0"])

  def leave_raw_mode(nil), do: :ok
  def leave_raw_mode(saved), do: stty([saved])

  defp stty(args) do
    case System.cmd("stty", ["-F", device() | args], stderr_to_stdout: true) do
      {output, 0} -> String.trim(output)
      _ -> nil
    end
  rescue
    ErlangError -> nil
  end
end

defmodule Shell.Editor do
  @moduledoc """
  A small stand-in for readline: typing, cursor keys, history and TAB completion. The
  line is a list of codepoints.
  """

  alias Shell.{Completer, Terminal}

  @doc "Returns the next line, or nil at end of input."
  def read_line(shell, prompt) do
    # Go raw before showing the prompt, so nothing typed straight away gets echoed by
    # the terminal behind our back.
    Terminal.enter_raw_mode(shell.terminal)
    Shell.write_out(prompt)
    entries = shell.history
    state = %{line: [], cursor: 0, position: length(entries), unfinished: [], previous_tab: false}
    line = edit(shell, prompt, entries, state)
    Terminal.leave_raw_mode(shell.terminal)
    line
  end

  # One byte from stdin (set to latin1, so bytes come through untouched), or nil at the end.
  defp read_byte do
    case IO.binread(:stdio, 1) do
      <<byte>> -> byte
      _ -> nil
    end
  end

  defp left(0), do: ""
  defp left(n), do: "\e[#{n}D"

  defp text(chars), do: List.to_string(chars)

  defp redraw(prompt, s), do: Shell.write_out("\r\e[K" <> prompt <> text(s.line) <> left(length(s.line) - s.cursor))

  defp edit(shell, prompt, entries, s) do
    key = read_byte()
    s1 = %{s | previous_tab: false}

    case key do
      nil ->
        if s.line == [], do: nil, else: text(s.line)

      k when k in [10, 13] ->
        Shell.write_out("\n")
        text(s.line)

      9 ->
        edit(shell, prompt, entries, %{complete(shell, prompt, s) | previous_tab: true})

      k when k in [8, 127] ->
        edit(shell, prompt, entries, delete_before_cursor(s1))

      27 ->
        s2 =
          with 0x5B <- read_byte(), code when code != nil <- read_byte() do
            escape(code, prompt, entries, s1)
          else
            _ -> s1
          end

        edit(shell, prompt, entries, s2)

      1 ->
        edit(shell, prompt, entries, move_to(s1, 0))

      5 ->
        edit(shell, prompt, entries, move_to(s1, length(s.line)))

      21 ->
        s2 = %{s1 | line: Enum.drop(s.line, s.cursor), cursor: 0}
        redraw(prompt, s2)
        edit(shell, prompt, entries, s2)

      3 ->
        Shell.write_out("^C\n" <> prompt)
        edit(shell, prompt, entries, %{s1 | line: [], cursor: 0, position: length(entries), unfinished: []})

      4 when s.line == [] ->
        Shell.write_out("\n")
        nil

      4 ->
        edit(shell, prompt, entries, delete_at_cursor(s1))

      k when k >= 0x20 ->
        edit(shell, prompt, entries, insert(s1, read_character(k)))

      _ ->
        edit(shell, prompt, entries, s1)
    end
  end

  defp escape(?A, prompt, entries, %{position: p} = s) when p > 0 do
    unfinished = if p == length(entries), do: s.line, else: s.unfinished
    replace_line(prompt, %{s | position: p - 1, unfinished: unfinished}, Enum.at(entries, p - 1))
  end

  defp escape(?B, prompt, entries, %{position: p} = s) when p < length(entries) do
    line = if p + 1 == length(entries), do: text(s.unfinished), else: Enum.at(entries, p + 1)
    replace_line(prompt, %{s | position: p + 1}, line)
  end

  defp escape(?C, _prompt, _entries, s), do: move_to(s, min(s.cursor + 1, length(s.line)))
  defp escape(?D, _prompt, _entries, s), do: move_to(s, max(s.cursor - 1, 0))
  defp escape(?H, _prompt, _entries, s), do: move_to(s, 0)
  defp escape(?F, _prompt, _entries, s), do: move_to(s, length(s.line))

  defp escape(?3, _prompt, _entries, s) do
    _ = read_byte() # the ~ that ends the Delete key's sequence
    delete_at_cursor(s)
  end

  defp escape(_code, _prompt, _entries, s), do: s

  # Non-ASCII characters arrive as several bytes, and the first says how many follow.
  defp read_character(first) do
    extra =
      cond do
        first >= 0xF0 -> 3
        first >= 0xE0 -> 2
        first >= 0xC0 -> 1
        true -> 0
      end

    bytes =
      Enum.reduce(1..extra//1, <<first>>, fn _, acc ->
        case read_byte() do
          nil -> acc
          byte -> acc <> <<byte>>
        end
      end)

    case :unicode.characters_to_list(bytes) do
      [c] -> c
      _ -> 0xFFFD
    end
  end

  defp complete(shell, prompt, s) do
    case Completer.complete(shell, s.line, s.cursor) do
      {start, {:replace, replacement}} ->
        inserted = String.to_charlist(replacement)
        line = Enum.take(s.line, start) ++ inserted ++ Enum.drop(s.line, s.cursor)
        s = %{s | line: line, cursor: start + length(inserted)}
        redraw(prompt, s)
        s

      {_start, {:choices, choices}} when s.previous_tab and choices != [] ->
        Shell.write_out("\n" <> Enum.join(choices, "  ") <> "\n")
        redraw(prompt, s)
        s

      _ ->
        Shell.write_out("\a")
        s
    end
  end

  defp insert(s, c) do
    {before, rest} = Enum.split(s.line, s.cursor)
    Shell.write_out(text([c | rest]) <> left(length(rest)))
    %{s | line: before ++ [c | rest], cursor: s.cursor + 1}
  end

  defp delete_before_cursor(%{cursor: 0} = s), do: s

  defp delete_before_cursor(s) do
    {before, rest} = Enum.split(s.line, s.cursor)
    Shell.write_out("\b" <> text(rest) <> " " <> left(length(rest) + 1))
    %{s | line: Enum.drop(before, -1) ++ rest, cursor: s.cursor - 1}
  end

  defp delete_at_cursor(s) do
    case Enum.split(s.line, s.cursor) do
      {_before, []} ->
        s

      {before, [_ | rest]} ->
        Shell.write_out(text(rest) <> " " <> left(length(rest) + 1))
        %{s | line: before ++ rest}
    end
  end

  defp move_to(s, position) do
    cond do
      position < s.cursor -> Shell.write_out(left(s.cursor - position))
      position > s.cursor -> Shell.write_out("\e[#{position - s.cursor}C")
      true -> :ok
    end

    %{s | cursor: position}
  end

  defp replace_line(prompt, s, line) do
    chars = String.to_charlist(line)
    s = %{s | line: chars, cursor: length(chars)}
    redraw(prompt, s)
    s
  end
end
