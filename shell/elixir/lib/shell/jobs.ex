defmodule Shell.Jobs do
  @moduledoc """
  Background job bookkeeping. A job is `%{number:, owner:, command:}`, where owner is
  the process that owns the job's programs; the job is finished once it's gone.
  """

  @doc "Numbers the job one above the newest, so numbers free up as jobs finish."
  def add(shell, owner, command) do
    number =
      case List.last(shell.jobs) do
        nil -> 1
        job -> job.number + 1
      end

    {%{shell | jobs: shell.jobs ++ [%{number: number, owner: owner, command: command}]}, number}
  end

  @doc """
  Reports finished jobs, and running ones too for the jobs builtin, then forgets the
  finished. Returns {shell, stdout_text, stderr_text} like a builtin.
  """
  def report(shell, include_running) do
    total = length(shell.jobs)

    {lines, kept} =
      shell.jobs
      |> Enum.with_index()
      |> Enum.map_reduce([], fn {job, i}, kept ->
        marker =
          case total - 1 - i do
            0 -> "+"
            1 -> "-"
            _ -> " "
          end

        if Process.alive?(job.owner) do
          line = if include_running, do: line(job, marker, "Running", job.command <> " &"), else: ""
          {line, [job | kept]}
        else
          {line(job, marker, "Done", job.command), kept}
        end
      end)

    {%{shell | jobs: Enum.reverse(kept)}, Enum.join(lines), ""}
  end

  defp line(job, marker, status, command) do
    "[#{job.number}]#{marker}  #{String.pad_trailing(status, 24)}#{command}\n"
  end
end
