defmodule Shell.Builtins do
  @moduledoc """
  The builtin commands. They don't write anywhere themselves: each returns the new shell
  state plus the text for stdout and stderr, and the caller sends that wherever the
  command's redirections and pipes say.
  """

  import Bitwise

  alias Shell.{History, Jobs, Parser}

  @names ~w(cd complete declare echo exit history jobs pwd type)

  def names, do: @names
  def builtin?(name), do: name in @names

  @doc "Full path of the first executable called `name` in PATH, or nil."
  def find_executable(name) do
    Enum.find_value(path_directories(), fn dir ->
      path = Path.join(dir, name)
      if executable_file?(path), do: path
    end)
  end

  def path_directories do
    (System.get_env("PATH") || "") |> String.split(":", trim: true)
  end

  def executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> (mode &&& 0o111) != 0
      _ -> false
    end
  end

  @doc "Where running `name` would land: a PATH search, unless it contains a slash."
  def locate(shell, name) do
    if String.contains?(name, "/") do
      path = Shell.resolve(shell, name)
      if executable_file?(path), do: path
    else
      find_executable(name)
    end
  end

  @doc "Runs a builtin. Returns {shell, stdout_text, stderr_text}."
  def run(shell, [name | args]), do: run(name, args, shell)

  defp run("echo", args, shell), do: {shell, Enum.join(args, " ") <> "\n", ""}
  defp run("exit", args, shell), do: {%{shell | exit: exit_status(args)}, "", ""}
  defp run("pwd", _args, shell), do: {shell, shell.cwd <> "\n", ""}
  defp run("jobs", _args, shell), do: Jobs.report(shell, true)

  defp run("type", names, shell) do
    {out, err} =
      Enum.reduce(names, {"", ""}, fn name, {out, err} ->
        cond do
          builtin?(name) -> {out <> "#{name} is a shell builtin\n", err}
          location = locate(shell, name) -> {out <> "#{name} is #{location}\n", err}
          true -> {out, err <> "#{name}: not found\n"}
        end
      end)

    {shell, out, err}
  end

  defp run("cd", args, shell) do
    case List.first(args) || Shell.variable(shell, "HOME") do
      nil ->
        {shell, "", "cd: HOME not set\n"}

      target ->
        # resolve/2 normalises without following symlinks, so pwd shows the path the
        # user went through.
        directory = Shell.resolve(shell, target)

        cond do
          File.dir?(directory) ->
            File.cd!(directory)
            {%{shell | cwd: directory}, "", ""}

          File.exists?(directory) ->
            {shell, "", "cd: #{target}: Not a directory\n"}

          true ->
            {shell, "", "cd: #{target}: No such file or directory\n"}
        end
    end
  end

  defp run("history", [], shell), do: {shell, History.format(shell.history, length(shell.history)), ""}

  defp run("history", [option | rest], shell) when option in ["-r", "-w", "-a"] do
    case List.first(rest) || System.get_env("HISTFILE") do
      nil ->
        {shell, "", "history: #{option}: needs a file name\n"}

      file ->
        path = Shell.resolve(shell, file)

        result =
          case option do
            "-r" -> History.read_from(shell, path)
            "-w" -> History.write_to(shell, path)
            "-a" -> History.append_unsaved_to(shell, path)
          end

        case result do
          {:ok, shell} -> {shell, "", ""}
          {:error, :enoent} -> {shell, "", "history: #{file}: No such file or directory\n"}
          {:error, reason} -> {shell, "", "history: #{file}: #{:file.format_error(reason)}\n"}
        end
    end
  end

  defp run("history", ["-c" | _], shell), do: {%{shell | history: [], saved: 0}, "", ""}

  defp run("history", [option | _], shell) do
    case Integer.parse(option) do
      {limit, ""} when limit >= 0 -> {shell, History.format(shell.history, limit), ""}
      _ -> {shell, "", "history: #{option}: numeric argument required\n"}
    end
  end

  defp run("complete", [], shell), do: run("complete", ["-p"], shell)

  defp run("complete", ["-C" | names], shell) do
    case names do
      [script | [_ | _] = commands] ->
        scripts = Enum.reduce(commands, shell.scripts, &Map.put(&2, &1, script))
        {%{shell | scripts: scripts}, "", ""}

      _ ->
        {shell, "", "complete: usage: complete -C script name [name ...]\n"}
    end
  end

  defp run("complete", ["-r"], shell), do: {%{shell | scripts: %{}}, "", ""}
  defp run("complete", ["-r" | names], shell), do: {%{shell | scripts: Map.drop(shell.scripts, names)}, "", ""}

  defp run("complete", ["-p" | names], shell) do
    names = if names == [], do: shell.scripts |> Map.keys() |> Enum.sort(), else: names

    {out, err} =
      Enum.reduce(names, {"", ""}, fn name, {out, err} ->
        case Map.fetch(shell.scripts, name) do
          {:ok, script} -> {out <> "complete -C '#{script}' #{name}\n", err}
          :error -> {out, err <> "complete: #{name}: no completion specification\n"}
        end
      end)

    {shell, out, err}
  end

  defp run("complete", [option | _], shell), do: {shell, "", "complete: #{option}: invalid option\n"}

  defp run("declare", args, shell) when args in [[], ["-p"]] do
    describe(shell, shell.variables |> Map.keys() |> Enum.sort())
  end

  defp run("declare", ["-p" | names], shell), do: describe(shell, names)

  defp run("declare", assignments, shell) do
    Enum.reduce(assignments, {shell, "", ""}, fn assignment, {shell, out, err} ->
      {name, value} =
        case String.split(assignment, "=", parts: 2) do
          [name, value] -> {name, value}
          [name] -> {name, nil}
        end

      cond do
        not Parser.valid_name?(name) ->
          {shell, out, err <> "declare: `#{assignment}': not a valid identifier\n"}

        value != nil ->
          {%{shell | variables: Map.put(shell.variables, name, value)}, out, err}

        true ->
          # declared, but with no value yet
          {%{shell | variables: Map.put_new(shell.variables, name, nil)}, out, err}
      end
    end)
  end

  defp run(_name, _args, shell), do: {shell, "", ""}

  defp describe(shell, names) do
    {out, err} =
      Enum.reduce(names, {"", ""}, fn name, {out, err} ->
        cond do
          Map.has_key?(shell.variables, name) ->
            case Map.fetch!(shell.variables, name) do
              nil -> {out <> "declare -- #{name}\n", err}
              value -> {out <> "declare -- #{name}=\"#{escape(value)}\"\n", err}
            end

          value = System.get_env(name) ->
            {out <> "declare -x #{name}=\"#{escape(value)}\"\n", err}

          true ->
            {out, err <> "declare: #{name}: not found\n"}
        end
      end)

    {shell, out, err}
  end

  defp escape(value), do: String.replace(value, ~r/[\\"$`]/, "\\\\\\0")

  defp exit_status([]), do: 0

  defp exit_status([arg | _]) do
    case Integer.parse(arg) do
      {status, ""} -> status
      _ -> 2
    end
  end
end
