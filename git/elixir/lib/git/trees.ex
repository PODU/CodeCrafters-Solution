defmodule Git.Trees do
  @moduledoc "Tree objects: a directory listing of names, modes and the hashes of what they point to."

  import Bitwise
  alias Git.Repository

  @directory "40000"
  @file_mode "100644"
  @executable "100755"
  @symlink "120000"
  @submodule "160000"

  def tree?(%{mode: mode}), do: mode == @directory

  @doc "Entries are `<mode> <name>NUL<20 raw hash bytes>`, back to back with no separators."
  def parse(<<>>), do: []

  def parse(content) do
    [mode, rest] = :binary.split(content, " ")
    [name, rest] = :binary.split(rest, <<0>>)
    <<hash::binary-size(20), rest::binary>> = rest
    [%{mode: mode, name: name, hash: Repository.to_hex(hash)} | parse(rest)]
  end

  @doc """
  Snapshots a directory as a tree, writing blobs and subtrees as it goes.
  Returns nil for a directory with nothing to store: Git can't record empty directories.
  """
  def write_tree(repo, directory) do
    entries =
      directory
      |> File.ls!()
      |> Enum.reject(&(&1 == ".git"))
      |> Enum.flat_map(&entry_for(repo, directory, &1))

    if entries == [], do: nil, else: Repository.write(repo, "tree", serialize(entries))
  end

  defp entry_for(repo, directory, name) do
    path = Path.join(directory, name)

    case File.lstat!(path) do
      %File.Stat{type: :symlink} ->
        {:ok, target} = File.read_link(path)
        [%{mode: @symlink, name: name, hash: Repository.write(repo, "blob", target)}]

      %File.Stat{type: :directory} ->
        case write_tree(repo, path) do
          nil -> []
          hash -> [%{mode: @directory, name: name, hash: hash}]
        end

      %File.Stat{mode: mode} ->
        file_mode = if executable?(mode), do: @executable, else: @file_mode
        [%{mode: file_mode, name: name, hash: Repository.write(repo, "blob", File.read!(path))}]
    end
  end

  # Only trusts the execute bit where the file system really has one. Git on Windows ignores it too.
  defp executable?(mode) do
    case :os.type() do
      {:win32, _} -> false
      _ -> (mode &&& 0o100) != 0
    end
  end

  # Git sorts by name, but compares a directory as if its name ended in "/".
  # So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
  # Binaries compare byte by byte, which is the order Git wants.
  defp serialize(entries) do
    entries
    |> Enum.sort_by(fn entry -> if tree?(entry), do: entry.name <> "/", else: entry.name end)
    |> Enum.map(fn entry -> [entry.mode, " ", entry.name, <<0>>, Repository.from_hex(entry.hash)] end)
    |> IO.iodata_to_binary()
  end

  @doc """
  Recreates a tree's files under a directory, and returns each one for the
  index. Used by clone to check out the work tree.
  """
  def checkout(repo, tree_hash, directory, prefix) do
    File.mkdir_p!(directory)
    {_type, content} = Repository.read(repo, tree_hash)

    Enum.flat_map(parse(content), fn %{mode: mode, name: name, hash: hash} ->
      target = Path.join(directory, name)
      path = prefix <> name

      case mode do
        @directory ->
          checkout(repo, hash, target, path <> "/")

        @symlink ->
          {_type, link} = Repository.read(repo, hash)
          File.ln_s!(link, target)
          [%{path: path, mode: mode, hash: hash, size: byte_size(link)}]

        @submodule ->
          # A submodule: just leave an empty directory.
          File.mkdir_p!(target)
          [%{path: path, mode: mode, hash: hash, size: 0}]

        _ ->
          {_type, data} = Repository.read(repo, hash)
          File.write!(target, data)
          if mode == @executable, do: File.chmod!(target, 0o755)
          [%{path: path, mode: mode, hash: hash, size: byte_size(data)}]
      end
    end)
  end
end
