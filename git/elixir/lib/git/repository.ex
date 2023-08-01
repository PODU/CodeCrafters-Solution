defmodule Git.Error do
  @moduledoc "A failure that the CLI reports as `fatal: <message>`."
  defexception [:message]
end

defmodule Git.Repository do
  @moduledoc """
  The .git directory, and the object database inside it. Every object is stored
  as its own zlib-compressed file, named after the SHA-1 of "<type> <size>\\0<content>".
  """

  defstruct [:work_tree, :git_dir]

  def open(work_tree), do: %__MODULE__{work_tree: work_tree, git_dir: Path.join(work_tree, ".git")}

  def init(repo, branch) do
    File.mkdir_p!(Path.join(repo.git_dir, "objects"))
    File.mkdir_p!(Path.join([repo.git_dir, "refs", "heads"]))
    File.mkdir_p!(Path.join([repo.git_dir, "refs", "tags"]))
    File.write!(Path.join(repo.git_dir, "HEAD"), "ref: refs/heads/#{branch}\n")
  end

  @doc "Stores an object, if it isn't already there, and returns its hash in hex."
  def write(repo, type, content) do
    stored = with_header(type, content)
    hash = sha1_hex(stored)
    file = object_path(repo, hash)

    unless File.exists?(file) do
      directory = Path.dirname(file)
      File.mkdir_p!(directory)
      # Write somewhere else first and move it into place, so a crash can't leave half an object behind.
      temporary = Path.join(directory, "tmp_obj_#{System.unique_integer([:positive])}")
      File.write!(temporary, :zlib.compress(stored))
      File.rename!(temporary, file)
    end

    hash
  end

  @doc "The hash an object would get, without storing it."
  def hash(type, content), do: sha1_hex(with_header(type, content))

  @doc "Returns `{type, content}`."
  def read(repo, hash) do
    file = object_path(repo, hash)

    unless byte_size(hash) == 40 and File.regular?(file) do
      raise Git.Error, "Not a valid object name #{hash}"
    end

    stored = file |> File.read!() |> :zlib.uncompress()
    [type, rest] = :binary.split(stored, " ")
    [_size, content] = :binary.split(rest, <<0>>)
    {type, content}
  end

  def write_ref(repo, name, hash) do
    ref = Path.join(repo.git_dir, name)
    File.mkdir_p!(Path.dirname(ref))
    File.write!(ref, hash <> "\n")
  end

  def sha1(data), do: :crypto.hash(:sha, data)

  def to_hex(bytes), do: Base.encode16(bytes, case: :lower)

  def from_hex(hex), do: Base.decode16!(hex, case: :lower)

  # The first two hex digits become a directory, so no one directory ends up with millions of files.
  defp object_path(repo, <<dir::binary-size(2), rest::binary>>),
    do: Path.join([repo.git_dir, "objects", dir, rest])

  defp object_path(repo, hash), do: Path.join([repo.git_dir, "objects", hash])

  defp with_header(type, content), do: [type, " ", Integer.to_string(byte_size(content)), <<0>>, content]

  defp sha1_hex(data), do: data |> sha1() |> to_hex()
end
