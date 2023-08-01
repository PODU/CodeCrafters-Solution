defmodule CLI do
  @moduledoc "The `your_program.sh` entry point: dispatches each git command."

  alias Git.{Clone, Commits, Repository, Trees}

  def main([]) do
    IO.puts(:stderr, "usage: ./your_program.sh <command> [<args>]")
    System.halt(1)
  end

  def main([command | args]) do
    # Everything goes to stdout as raw bytes: blob contents must come out exactly as stored.
    :io.setopts(:standard_io, encoding: :latin1)
    repo = Repository.open(File.cwd!())

    try do
      run(repo, command, args)
    rescue
      error -> fatal(Exception.message(error))
    catch
      kind, reason -> fatal(Exception.format_banner(kind, reason))
    end
  end

  # Like git, errors print "fatal: ..." and exit with 128.
  defp fatal(message) do
    IO.puts(:stderr, "fatal: " <> message)
    System.halt(128)
  end

  defp out(data), do: IO.binwrite(:stdio, data)

  defp run(repo, "init", _args) do
    Repository.init(repo, "main")
    out("Initialized git directory\n")
  end

  defp run(repo, "cat-file", [flag, hash]) do
    {type, content} = Repository.read(repo, hash)

    case flag do
      "-t" -> out([type, "\n"])
      "-s" -> out([Integer.to_string(byte_size(content)), "\n"])
      "-p" when type == "tree" -> print_tree(content, false)
      # No newline of our own: blob contents come out exactly as stored.
      "-p" -> out(content)
      _ -> raise Git.Error, "unknown cat-file option #{flag}"
    end
  end

  defp run(repo, "hash-object", [flag | _] = args) do
    content = File.read!(List.last(args))

    hash =
      if flag == "-w", do: Repository.write(repo, "blob", content), else: Repository.hash("blob", content)

    out([hash, "\n"])
  end

  defp run(repo, "ls-tree", [flag | _] = args) do
    case Repository.read(repo, List.last(args)) do
      {"tree", content} -> print_tree(content, flag == "--name-only")
      _ -> raise Git.Error, "not a tree object"
    end
  end

  defp run(repo, "write-tree", _args) do
    # An empty work tree still has a tree: the empty one.
    hash = Trees.write_tree(repo, repo.work_tree) || Repository.write(repo, "tree", "")
    out([hash, "\n"])
  end

  # commit-tree <tree> [-p <parent>]... -m <message>
  defp run(repo, "commit-tree", [tree | rest]) do
    {parents, messages} = commit_arguments(rest, [], [])
    # Several -m flags become separate paragraphs, the way git does it.
    hash = Commits.commit(repo, tree, parents, Enum.join(messages, "\n\n"))
    out([hash, "\n"])
  end

  defp run(_repo, "clone", [url | rest]) do
    directory =
      case rest do
        [given | _] -> given
        [] -> default_directory_for(url)
      end

    target = Path.expand(directory)
    File.mkdir_p!(target)
    Clone.into(url, target)
  end

  defp run(_repo, command, _args)
       when command in ["cat-file", "hash-object", "ls-tree", "commit-tree", "clone"] do
    raise Git.Error, "missing arguments for #{command}"
  end

  defp run(_repo, command, _args) do
    IO.puts(:stderr, "Unknown command: #{command}")
    System.halt(1)
  end

  defp print_tree(content, names_only) do
    for entry <- Trees.parse(content) do
      if names_only do
        out([entry.name, "\n"])
      else
        # The stored mode for a directory is 40000, but ls-tree pads it to six digits.
        mode = String.pad_leading(entry.mode, 6, "0")

        type =
          cond do
            Trees.tree?(entry) -> "tree"
            entry.mode == "160000" -> "commit"
            true -> "blob"
          end

        out([mode, " ", type, " ", entry.hash, "\t", entry.name, "\n"])
      end
    end

    :ok
  end

  defp commit_arguments(["-p", parent | rest], parents, messages),
    do: commit_arguments(rest, [parent | parents], messages)

  defp commit_arguments(["-m", message | rest], parents, messages),
    do: commit_arguments(rest, parents, [message | messages])

  defp commit_arguments([_ | rest], parents, messages), do: commit_arguments(rest, parents, messages)
  defp commit_arguments([], parents, messages), do: {Enum.reverse(parents), Enum.reverse(messages)}

  # Like git: https://github.com/user/project.git clones into "project".
  defp default_directory_for(url) do
    url
    |> String.trim_trailing("/")
    |> String.split("/")
    |> List.last()
    |> String.replace_suffix(".git", "")
  end
end
