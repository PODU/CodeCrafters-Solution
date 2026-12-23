using System.Net.Http.Headers;
using System.Text;

/// <summary>
/// git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
///   1. GET  &lt;url&gt;/info/refs?service=git-upload-pack   which branches and tags exist
///   2. POST &lt;url&gt;/git-upload-pack                      "I want these", and a packfile comes back
/// Then unpack the objects, write the refs, and check out the files.
/// </summary>
sealed class Clone
{
    private const string UserAgent = "git/2.0 (codecrafters-csharp)";

    private readonly HttpClient _http;
    private readonly string _url;

    public Clone(string url)
    {
        _url = url.TrimEnd('/');
        // The default handler follows redirects already.
        _http = new HttpClient { Timeout = TimeSpan.FromMinutes(5) };
        _http.DefaultRequestHeaders.UserAgent.ParseAdd(UserAgent);
    }

    private record Advertisement(Dictionary<string, string> Refs, List<string> Order, string DefaultBranch);

    public async Task IntoAsync(string directory)
    {
        Advertisement adv = await DiscoverRefsAsync();
        if (adv.Refs.Count == 0)
        {
            throw new GitException("the remote repository is empty");
        }

        var repository = new Repository(directory);
        repository.Init(adv.DefaultBranch);
        var wants = adv.Order.Select(name => adv.Refs[name]).Distinct().ToList();
        int count = Packfile.UnpackInto(await FetchPackAsync(wants), repository);
        Console.Error.WriteLine($"Unpacked {count} objects");

        // Branches become remote-tracking refs, as in a normal clone. The default
        // branch also gets a local branch, since it's the one we check out.
        foreach (string name in adv.Order)
        {
            string hash = adv.Refs[name];
            if (name.StartsWith("refs/heads/"))
            {
                repository.WriteRef("refs/remotes/origin/" + name["refs/heads/".Length..], hash);
            }
            else if (name.StartsWith("refs/tags/"))
            {
                repository.WriteRef(name, hash);
            }
        }
        string branch = adv.DefaultBranch;
        if (!adv.Refs.TryGetValue("HEAD", out string? head))
        {
            throw new GitException("the remote didn't say what HEAD is");
        }
        repository.WriteRef("refs/heads/" + branch, head);
        File.WriteAllText(Path.Combine(repository.GitDirectory, "config"),
            "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"
            + $"[remote \"origin\"]\n\turl = {_url}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
            + $"[branch \"{branch}\"]\n\tremote = origin\n"
            + $"\tmerge = refs/heads/{branch}\n");

        var checkedOut = new List<GitIndex.Entry>();
        Trees.Checkout(repository, Commits.TreeOf(repository, head), repository.WorkTree, "", checkedOut);
        GitIndex.Write(repository, checkedOut);
    }

    private async Task<Advertisement> DiscoverRefsAsync()
    {
        using HttpResponseMessage response = await _http.GetAsync(_url + "/info/refs?service=git-upload-pack");
        if (!response.IsSuccessStatusCode)
        {
            throw new GitException($"couldn't list refs: HTTP {(int)response.StatusCode}");
        }
        byte[] body = await response.Content.ReadAsByteArrayAsync();

        // The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
        // server's capabilities after a NUL, including which branch HEAD points to.
        var refs = new Dictionary<string, string>();
        var order = new List<string>();
        string defaultBranch = "main";
        var lines = new PktLines(body);
        while (lines.HasMore)
        {
            byte[]? line = lines.Next();
            if (line is null)
            {
                continue; // flush packets separate the service banner from the refs
            }
            string text = Encoding.UTF8.GetString(line).TrimEnd();
            if (text.StartsWith('#'))
            {
                continue;
            }
            int nul = text.IndexOf('\0');
            if (nul >= 0)
            {
                foreach (string capability in text[(nul + 1)..].Split(' '))
                {
                    const string symref = "symref=HEAD:refs/heads/";
                    if (capability.StartsWith(symref))
                    {
                        defaultBranch = capability[symref.Length..];
                    }
                }
                text = text[..nul];
            }
            string[] parts = text.Split(' ', 2);
            if (parts.Length == 2 && !parts[1].EndsWith("^{}"))
            {
                if (!refs.ContainsKey(parts[1]))
                {
                    order.Add(parts[1]);
                }
                refs[parts[1]] = parts[0];
            }
        }
        if (!refs.ContainsKey("HEAD") && refs.TryGetValue("refs/heads/" + defaultBranch, out string? tip))
        {
            refs["HEAD"] = tip;
            order.Add("HEAD");
        }
        return new Advertisement(refs, order, defaultBranch);
    }

    /// <summary>Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is.</summary>
    private async Task<byte[]> FetchPackAsync(List<string> wants)
    {
        using var request = new MemoryStream();
        for (int i = 0; i < wants.Count; i++)
        {
            // ofs-delta lets the server use the smaller kind of delta. We can read both.
            PktLines.Write(request, $"want {wants[i]}{(i == 0 ? " ofs-delta" : "")}\n");
        }
        PktLines.WriteFlush(request);
        PktLines.Write(request, "done\n");

        var content = new ByteArrayContent(request.ToArray());
        content.Headers.ContentType = new MediaTypeHeaderValue("application/x-git-upload-pack-request");
        using var message = new HttpRequestMessage(HttpMethod.Post, _url + "/git-upload-pack") { Content = content };
        message.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/x-git-upload-pack-result"));
        using HttpResponseMessage response = await _http.SendAsync(message);
        if (!response.IsSuccessStatusCode)
        {
            throw new GitException($"couldn't fetch objects: HTTP {(int)response.StatusCode}");
        }

        // The server says NAK (we have no objects in common), and the raw pack follows.
        var lines = new PktLines(await response.Content.ReadAsByteArrayAsync());
        while (lines.HasMore)
        {
            byte[]? line = lines.Next();
            if (line is not null && Encoding.ASCII.GetString(line).StartsWith("NAK"))
            {
                return lines.Rest();
            }
        }
        throw new GitException("the server's answer has no packfile in it");
    }
}
