defmodule Git.Clone do
  @moduledoc """
  git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):

    1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
    2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back

  Then unpack the objects, write the refs, and check out the files.
  """

  alias Git.{Commits, Index, Packfile, PktLine, Repository, Trees}

  @user_agent ~c"git/2.0 (codecrafters-elixir)"

  def into(url, directory) do
    url = String.replace_suffix(url, "/", "")
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    {refs, default_branch} = discover_refs(url)
    if refs == [], do: raise(Git.Error, "the remote repository is empty")

    repo = Repository.open(directory)
    Repository.init(repo, default_branch)
    pack = fetch_pack(url, refs |> Enum.map(&elem(&1, 1)) |> Enum.uniq())
    count = Packfile.unpack_into(pack, repo)
    IO.puts(:stderr, "Unpacked #{count} objects")

    # Branches become remote-tracking refs, as in a normal clone. The default
    # branch also gets a local branch, since it's the one we check out.
    for {name, hash} <- refs do
      case name do
        "refs/heads/" <> branch -> Repository.write_ref(repo, "refs/remotes/origin/" <> branch, hash)
        "refs/tags/" <> _ -> Repository.write_ref(repo, name, hash)
        _ -> :ok
      end
    end

    head =
      case List.keyfind(refs, "HEAD", 0) do
        {_, hash} -> hash
        nil -> raise Git.Error, "the remote has no HEAD"
      end

    Repository.write_ref(repo, "refs/heads/" <> default_branch, head)

    File.write!(
      Path.join(repo.git_dir, "config"),
      "[core]\n\trepositoryformatversion = 0\n\tbare = false\n" <>
        "[remote \"origin\"]\n\turl = #{url}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n" <>
        "[branch \"#{default_branch}\"]\n\tremote = origin\n" <>
        "\tmerge = refs/heads/#{default_branch}\n"
    )

    checked_out = Trees.checkout(repo, Commits.tree_of(repo, head), directory, "")
    Index.write(repo, checked_out)
  end

  # Returns the refs as {name, hash} pairs in the order the server sent them, and the default branch.
  defp discover_refs(url) do
    request = {String.to_charlist(url <> "/info/refs?service=git-upload-pack"), [{~c"user-agent", @user_agent}]}
    {status, body} = http(:get, request, 60_000)
    if status != 200, do: raise(Git.Error, "couldn't list refs: HTTP #{status}")

    # The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
    # server's capabilities after a NUL, including which branch HEAD points to.
    {refs, default_branch} =
      body
      |> PktLine.decode_all()
      # Flush packets separate the service banner from the refs.
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&String.trim_trailing/1)
      |> Enum.reject(&String.starts_with?(&1, "#"))
      |> Enum.reduce({[], "main"}, &parse_ref_line/2)

    refs = Enum.reverse(refs)

    refs =
      case {List.keyfind(refs, "HEAD", 0), List.keyfind(refs, "refs/heads/" <> default_branch, 0)} do
        {nil, {_, hash}} -> refs ++ [{"HEAD", hash}]
        _ -> refs
      end

    {refs, default_branch}
  end

  defp parse_ref_line(text, {refs, branch}) do
    {ref_part, branch} =
      case :binary.split(text, <<0>>) do
        [ref_part, capabilities] -> {ref_part, default_branch_from(capabilities, branch)}
        [ref_part] -> {ref_part, branch}
      end

    case String.split(ref_part, " ", parts: 2) do
      [hash, name] ->
        if String.ends_with?(name, "^{}"), do: {refs, branch}, else: {[{name, hash} | refs], branch}

      _ ->
        {refs, branch}
    end
  end

  defp default_branch_from(capabilities, current) do
    capabilities
    |> String.split(" ")
    |> Enum.find_value(current, fn
      "symref=HEAD:refs/heads/" <> branch -> branch
      _ -> nil
    end)
  end

  # Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is.
  defp fetch_pack(url, wants) do
    want_lines =
      wants
      |> Enum.with_index()
      |> Enum.map(fn {want, index} ->
        # ofs-delta lets the server use the smaller kind of delta. We can read both.
        PktLine.encode("want #{want}#{if index == 0, do: " ofs-delta", else: ""}\n")
      end)

    body = IO.iodata_to_binary([want_lines, PktLine.flush(), PktLine.encode("done\n")])

    request =
      {String.to_charlist(url <> "/git-upload-pack"),
       [{~c"user-agent", @user_agent}, {~c"accept", ~c"application/x-git-upload-pack-result"}],
       ~c"application/x-git-upload-pack-request", body}

    {status, response} = http(:post, request, 300_000)
    if status != 200, do: raise(Git.Error, "couldn't fetch objects: HTTP #{status}")
    after_nak(response)
  end

  # The server says NAK (we have no objects in common), and the raw pack follows.
  defp after_nak(data) when byte_size(data) < 4,
    do: raise(Git.Error, "the server's answer has no packfile in it")

  defp after_nak(data) do
    case PktLine.next(data) do
      {"NAK" <> _, rest} -> rest
      {_, rest} -> after_nak(rest)
    end
  end

  defp http(method, request, timeout) do
    http_options = [
      timeout: timeout,
      autoredirect: true,
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 4,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]

    case :httpc.request(method, request, http_options, body_format: :binary) do
      {:ok, {{_version, status, _reason}, _headers, body}} -> {status, body}
      {:error, reason} -> raise Git.Error, "HTTP request failed: #{inspect(reason)}"
    end
  end
end
