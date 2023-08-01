defmodule Git.Index do
  @moduledoc """
  Writes .git/index, the staging area, after a checkout. Without it, real git
  thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).
  """

  alias Git.Repository

  def write(repo, entries) do
    # Binaries sort byte by byte, the order the index needs.
    sorted = Enum.sort_by(entries, & &1.path)
    body = IO.iodata_to_binary(["DIRC", <<2::32, length(sorted)::32>>, Enum.map(sorted, &encode/1)])
    # The file ends with a checksum of everything before it.
    File.write!(Path.join(repo.git_dir, "index"), [body, Repository.sha1(body)])
  end

  defp encode(%{path: path, mode: mode, hash: hash, size: size}) do
    # Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
    padding = 8 - rem(62 + byte_size(path), 8)

    [
      # ctime, mtime, device and inode are left at zero. Git sees the stat
      # data doesn't match, checks the contents instead, and fills it in.
      :binary.copy(<<0>>, 24),
      <<String.to_integer(mode, 8)::32, 0::32, 0::32, size::32>>,
      Repository.from_hex(hash),
      <<min(byte_size(path), 0xFFF)::16>>,
      path,
      :binary.copy(<<0>>, padding)
    ]
  end
end
