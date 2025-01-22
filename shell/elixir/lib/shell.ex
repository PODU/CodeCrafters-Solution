defmodule Shell do
  @moduledoc """
  The read-eval-print loop, and the state that builtins are allowed to change.

  * `cwd`: logical, the path the user went through, symlinks untouched
  * `variables`: name => value, or nil when declared without a value
  * `scripts`: command => completion script (`complete -C`)
  * `history`: oldest first; `saved` counts the entries already on disk
  * `jobs`: see `Shell.Jobs`
  * `terminal`: the saved terminal settings, or nil when stdin isn't a terminal
  """

  alias Shell.{Builtins, Editor, History, Jobs, Parser, Runner}

  defstruct cwd: "/", variables: %{}, scripts: %{}, history: [], saved: 0, jobs: [], exit: nil, terminal: nil

  def write_out(text), do: IO.binwrite(:stdio, text)
  def write_err(text), do: IO.binwrite(:standard_error, text)

  @doc "Shell variables win, then the environment."
  def variable(shell, name), do: Map.get(shell.variables, name) || System.get_env(name)

  @doc """
  An absolute, lexically normalised path. Symlinks are left alone, so pwd shows the path
  the user went through.
  """
  def resolve(shell, path) do
    joined = if String.starts_with?(path, "/"), do: path, else: shell.cwd <> "/" <> path

    parts =
      joined
      |> String.split("/")
      |> Enum.reduce([], fn
        part, acc when part in ["", "."] -> acc
        "..", acc -> Enum.drop(acc, 1)
        part, acc -> [part | acc]
      end)

    "/" <> (parts |> Enum.reverse() |> Enum.join("/"))
  end

  def run do
    shell = %Shell{cwd: File.cwd!(), terminal: Shell.Terminal.save()}
    history_file = System.get_env("HISTFILE")
    shell = if history_file, do: History.load_at_startup(shell, resolve(shell, history_file)), else: shell

    shell = loop(shell)

    if history_file, do: History.append_unsaved_to(shell, resolve(shell, history_file))
    shell.exit || 0
  end

  defp loop(shell) do
    {shell, done, _} = Jobs.report(shell, false)
    write_out(done)

    case Editor.read_line(shell, "$ ") do
      nil ->
        shell

      line ->
        if String.trim(line) == "" do
          loop(shell)
        else
          shell = execute(%{shell | history: shell.history ++ [line]}, line)
          if shell.exit, do: shell, else: loop(shell)
        end
    end
  end

  defp execute(shell, line) do
    case Parser.parse(line, &variable(shell, &1)) do
      {:error, token} ->
        write_err("syntax error near unexpected token `#{token}'\n")
        shell

      {:ok, {[], _}} ->
        shell

      {:ok, {commands, background}} ->
        case Runner.run(shell, commands, background) do
          {shell, nil} ->
            shell

          {shell, {owner, os_pid}} ->
            command = line |> String.trim() |> String.trim_trailing("&") |> String.trim()
            {shell, number} = Jobs.add(shell, owner, command)
            write_out("[#{number}] #{os_pid}\n")
            shell
        end
    end
  end

  @doc false
  def builtin_names, do: Builtins.names()
end
