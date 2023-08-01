defmodule Git.Commits do
  @moduledoc "Commit objects are plain text: headers, a blank line, then the message."

  alias Git.Repository

  @author "CodeCrafters Elixir <elixir@codecrafters.io>"

  def commit(repo, tree, parents, message) do
    timestamp = timestamp()

    text = [
      "tree #{tree}\n",
      Enum.map(parents, &"parent #{&1}\n"),
      "author #{@author} #{timestamp}\n",
      "committer #{@author} #{timestamp}\n",
      "\n",
      message,
      # git ends a non-empty message with a newline; an empty one stays empty
      if(message == "" or String.ends_with?(message, "\n"), do: "", else: "\n")
    ]

    Repository.write(repo, "commit", IO.iodata_to_binary(text))
  end

  @doc "The tree a commit points to, from its first line: `tree <hash>`."
  def tree_of(repo, commit_hash) do
    case Repository.read(repo, commit_hash) do
      {"commit", content} ->
        [first_line | _] = String.split(content, "\n", parts: 2)
        "tree " <> hash = first_line
        String.trim(hash)

      {type, _} ->
        raise Git.Error, "#{commit_hash} is a #{type}, not a commit"
    end
  end

  # Seconds since the epoch and the local UTC offset, like "1700000000 +0530".
  defp timestamp do
    utc = :calendar.universal_time()
    local = :calendar.universal_time_to_local_time(utc)

    offset_minutes =
      div(:calendar.datetime_to_gregorian_seconds(local) - :calendar.datetime_to_gregorian_seconds(utc), 60)

    sign = if offset_minutes < 0, do: "-", else: "+"
    minutes = abs(offset_minutes)
    epoch = :calendar.datetime_to_gregorian_seconds(utc) - 62_167_219_200
    "#{epoch} #{sign}#{pad(div(minutes, 60))}#{pad(rem(minutes, 60))}"
  end

  defp pad(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")
end
