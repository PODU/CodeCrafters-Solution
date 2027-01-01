defmodule Lox.Output do
  @moduledoc """
  Buffers everything the program prints to stdout, so it can be written in one
  go right before the program exits.
  """

  def print(line) do
    Process.put(:lox_stdout, [Process.get(:lox_stdout, []), line, "\n"])
    :ok
  end

  def flush do
    IO.binwrite(:stdio, Process.get(:lox_stdout, []))
    Process.put(:lox_stdout, [])
    :ok
  end
end
