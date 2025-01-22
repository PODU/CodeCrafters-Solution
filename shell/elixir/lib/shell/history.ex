defmodule Shell.History do
  @moduledoc """
  Command history file handling. The entries live in the shell state (`history`, oldest
  first); `saved` counts the ones already on disk, so `history -a` skips them.
  """

  @doc "The most recent entries, numbered from 1 over the whole history."
  def format(entries, limit) do
    start = max(length(entries) - limit, 0)

    entries
    |> Enum.with_index(1)
    |> Enum.drop(start)
    |> Enum.map_join(fn {entry, n} -> String.pad_leading(Integer.to_string(n), 5) <> "  " <> entry <> "\n" end)
  end

  def read_from(shell, path) do
    with {:ok, text} <- File.read(path) do
      lines = text |> String.split(["\r\n", "\n"]) |> Enum.reject(&(String.trim(&1) == ""))
      {:ok, %{shell | history: shell.history ++ lines}}
    end
  end

  def write_to(shell, path) do
    with :ok <- File.write(path, lines(shell.history)) do
      {:ok, %{shell | saved: length(shell.history)}}
    end
  end

  def append_unsaved_to(shell, path) do
    with :ok <- File.write(path, lines(Enum.drop(shell.history, shell.saved)), [:append]) do
      {:ok, %{shell | saved: length(shell.history)}}
    end
  end

  @doc "A missing HISTFILE just means starting with no history."
  def load_at_startup(shell, path) do
    shell =
      case read_from(shell, path) do
        {:ok, shell} -> shell
        {:error, _} -> shell
      end

    %{shell | saved: length(shell.history)}
  end

  defp lines(entries), do: Enum.map_join(entries, &(&1 <> "\n"))
end
