using System.Text;

if (args.Length == 0)
{
    Console.Error.WriteLine("usage: ./your_program.sh <command> [<args>]");
    return 1;
}

using Stream stdout = Console.OpenStandardOutput();
var repository = new Repository(Directory.GetCurrentDirectory());

try
{
    switch (args[0])
    {
        case "init":
            repository.Init("main");
            WriteLine("Initialized git directory");
            break;
        case "cat-file":
            CatFile(Arg(1), Arg(2));
            break;
        case "hash-object":
            HashObject();
            break;
        case "ls-tree":
            LsTree();
            break;
        case "write-tree":
            WriteLine(Trees.WriteTree(repository, repository.WorkTree) ?? repository.Write("tree", []));
            break;
        case "commit-tree":
            CommitTree();
            break;
        case "clone":
        {
            string target = Path.GetFullPath(args.Length > 2 ? args[2] : DefaultDirectoryFor(Arg(1)));
            Directory.CreateDirectory(target);
            await new Clone(Arg(1)).IntoAsync(target);
            break;
        }
        default:
            Console.Error.WriteLine($"Unknown command: {args[0]}");
            return 1;
    }
}
catch (Exception e) when (e is GitException or IOException or UnauthorizedAccessException
                              or HttpRequestException or TaskCanceledException)
{
    stdout.Flush();
    Console.Error.WriteLine($"fatal: {e.Message}");
    return 128; // what git itself exits with on fatal errors
}
stdout.Flush();
return 0;

string Arg(int index) =>
    index < args.Length ? args[index] : throw new GitException($"missing argument for {args[0]}");

// Always "\n", never "\r\n": the output has to look the same on every platform.
void WriteLine(string text) => stdout.Write(Encoding.UTF8.GetBytes(text + "\n"));

void CatFile(string flag, string hash)
{
    GitObject obj = repository.Read(repository.Resolve(hash));
    switch (flag)
    {
        case "-t":
            WriteLine(obj.Type);
            break;
        case "-s":
            WriteLine(obj.Content.Length.ToString());
            break;
        case "-p" when obj.Type == "tree":
            PrintTree(obj, namesOnly: false);
            break;
        case "-p":
            // No newline of our own: blob contents come out exactly as stored.
            stdout.Write(obj.Content);
            break;
        default:
            throw new GitException($"unknown cat-file option {flag}");
    }
}

void HashObject()
{
    bool write = Arg(1) == "-w";
    byte[] content = File.ReadAllBytes(args[^1]);
    WriteLine(write ? repository.Write("blob", content) : Repository.Hash("blob", content));
}

void LsTree()
{
    bool namesOnly = Arg(1) == "--name-only";
    GitObject tree = repository.Read(repository.Resolve(args[^1]));
    if (tree.Type != "tree")
    {
        throw new GitException("not a tree object");
    }
    PrintTree(tree, namesOnly);
}

void PrintTree(GitObject tree, bool namesOnly)
{
    foreach (Trees.Entry entry in Trees.Parse(tree.Content))
    {
        if (namesOnly)
        {
            WriteLine(entry.Name);
            continue;
        }
        // The stored mode for a directory is 40000, but ls-tree pads it to six digits.
        string type = entry.IsTree ? "tree" : entry.Mode == Trees.SubmoduleMode ? "commit" : "blob";
        WriteLine($"{entry.Mode.PadLeft(6, '0')} {type} {entry.Hash}\t{entry.Name}");
    }
}

// commit-tree <tree> [-p <parent>]... [-m <message>]
void CommitTree()
{
    const string notFound = "not a valid object name"; // lowercase here, unlike cat-file's
    string tree = repository.Resolve(Arg(1), notFound);
    var parents = new List<string>();
    var message = new StringBuilder();
    bool messageGiven = false;
    for (int i = 2; i < args.Length; i++)
    {
        switch (args[i])
        {
            case "-p":
                parents.Add(repository.Resolve(Arg(++i), notFound));
                break;
            case "-m":
                // Several -m flags become separate paragraphs, the way git does it.
                if (message.Length > 0)
                {
                    message.Append("\n\n");
                }
                message.Append(Arg(++i));
                messageGiven = true;
                break;
        }
    }
    if (!messageGiven)
    {
        // Without -m, git reads the message from stdin and keeps it exactly as given.
        using var stdin = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false), detectEncodingFromByteOrderMarks: false);
        message.Append(stdin.ReadToEnd());
    }
    else if (message.Length > 0 && message[^1] != '\n')
    {
        message.Append('\n'); // git always ends an -m message with a newline
    }
    WriteLine(Commits.Commit(repository, tree, parents, message.ToString()));
}

// Like git: https://github.com/user/project.git clones into "project".
static string DefaultDirectoryFor(string url)
{
    string name = url.TrimEnd('/');
    name = name[(name.LastIndexOf('/') + 1)..];
    return name.EndsWith(".git") ? name[..^4] : name;
}
