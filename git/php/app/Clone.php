<?php

declare(strict_types=1);

require_once __DIR__ . '/Repository.php';
require_once __DIR__ . '/Trees.php';
require_once __DIR__ . '/Commits.php';
require_once __DIR__ . '/PktLines.php';
require_once __DIR__ . '/Packfile.php';
require_once __DIR__ . '/GitIndex.php';

/**
 * git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
 *   1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
 *   2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back
 * Then unpack the objects, write the refs, and check out the files.
 */
final class GitClone
{
    private const USER_AGENT = 'git/2.0 (codecrafters-php)';

    private readonly string $url;

    public function __construct(string $url)
    {
        $this->url = rtrim($url, '/');
    }

    /** Like git: https://github.com/user/project.git clones into "project". */
    public static function defaultDirectoryFor(string $url): string
    {
        $name = rtrim($url, '/');
        $name = substr($name, strrpos($name, '/') + 1);
        return str_ends_with($name, '.git') ? substr($name, 0, -4) : $name;
    }

    public function into(string $directory): void
    {
        [$refs, $defaultBranch] = $this->discoverRefs();
        $head = $refs['HEAD'] ?? throw new GitError('the remote repository is empty');

        Repository::makeDirectory($directory);
        $repository = new Repository($directory);
        $repository->init($defaultBranch);
        $pack = $this->fetchPack(array_values(array_unique(array_values($refs))));
        $count = Packfile::unpackInto($pack, $repository);
        fwrite(STDERR, "Unpacked {$count} objects\n");

        // Branches become remote-tracking refs, as in a normal clone. The default
        // branch also gets a local branch, since it's the one we check out.
        foreach ($refs as $name => $hash) {
            $name = (string) $name;
            if (str_starts_with($name, 'refs/heads/')) {
                $repository->writeRef('refs/remotes/origin/' . substr($name, strlen('refs/heads/')), $hash);
            } elseif (str_starts_with($name, 'refs/tags/')) {
                $repository->writeRef($name, $hash);
            }
        }
        $repository->writeRef("refs/heads/{$defaultBranch}", $head);
        Repository::writeFile(
            "{$repository->gitDir}/config",
            "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"
            . "[remote \"origin\"]\n\turl = {$this->url}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
            . "[branch \"{$defaultBranch}\"]\n\tremote = origin\n"
            . "\tmerge = refs/heads/{$defaultBranch}\n",
        );

        $checkedOut = [];
        Trees::checkout($repository, Commits::treeOf($repository, $head), $directory, '', $checkedOut);
        GitIndex::write($repository, $checkedOut);
    }

    /** @return array{array<string, string>, string} the refs (name => hash) and the default branch */
    private function discoverRefs(): array
    {
        $body = $this->request("{$this->url}/info/refs?service=git-upload-pack");

        // The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
        // server's capabilities after a NUL, including which branch HEAD points to.
        $refs = [];
        $defaultBranch = 'main';
        $lines = new PktLines($body);
        while ($lines->hasMore()) {
            $line = $lines->next();
            if ($line === null) {
                continue; // flush packets separate the service banner from the refs
            }
            $text = rtrim($line);
            if (str_starts_with($text, '#')) {
                continue;
            }
            $nul = strpos($text, "\0");
            if ($nul !== false) {
                foreach (explode(' ', substr($text, $nul + 1)) as $capability) {
                    if (str_starts_with($capability, 'symref=HEAD:refs/heads/')) {
                        $defaultBranch = substr($capability, strlen('symref=HEAD:refs/heads/'));
                    }
                }
                $text = substr($text, 0, $nul);
            }
            $parts = explode(' ', $text, 2);
            if (count($parts) === 2 && !str_ends_with($parts[1], '^{}')) {
                $refs[$parts[1]] = $parts[0];
            }
        }
        if (!isset($refs['HEAD']) && isset($refs["refs/heads/{$defaultBranch}"])) {
            $refs['HEAD'] = $refs["refs/heads/{$defaultBranch}"];
        }
        return [$refs, $defaultBranch];
    }

    /**
     * Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is.
     * @param list<string> $wants
     */
    private function fetchPack(array $wants): string
    {
        $request = '';
        foreach ($wants as $i => $want) {
            // ofs-delta lets the server use the smaller kind of delta. We can read both.
            $request .= PktLines::line("want {$want}" . ($i === 0 ? ' ofs-delta' : '') . "\n");
        }
        $request .= PktLines::FLUSH . PktLines::line("done\n");
        $response = $this->request("{$this->url}/git-upload-pack", $request, [
            'Content-Type: application/x-git-upload-pack-request',
            'Accept: application/x-git-upload-pack-result',
        ]);

        // The server says NAK (we have no objects in common), and the raw pack follows.
        $lines = new PktLines($response);
        while ($lines->hasMore()) {
            $line = $lines->next();
            if ($line !== null && str_starts_with($line, 'NAK')) {
                return $lines->rest();
            }
        }
        throw new GitError("the server's answer has no packfile in it");
    }

    /** GETs the URL, or POSTs $body when there is one. @param list<string> $headers */
    private function request(string $url, ?string $body = null, array $headers = []): string
    {
        $curl = curl_init($url);
        if ($curl === false) {
            throw new GitError("couldn't start a request to {$url}");
        }
        curl_setopt_array($curl, [
            CURLOPT_RETURNTRANSFER => true,
            CURLOPT_FOLLOWLOCATION => true,
            CURLOPT_USERAGENT => self::USER_AGENT,
            CURLOPT_TIMEOUT => 300,
            CURLOPT_HTTPHEADER => $headers,
        ]);
        if ($body !== null) {
            curl_setopt($curl, CURLOPT_POST, true);
            curl_setopt($curl, CURLOPT_POSTFIELDS, $body);
        }
        $response = curl_exec($curl);
        if (!is_string($response)) {
            throw new GitError("couldn't reach {$url}: " . curl_error($curl));
        }
        $status = curl_getinfo($curl, CURLINFO_RESPONSE_CODE);
        if ($status !== 200) {
            throw new GitError("HTTP {$status} from {$url}");
        }
        return $response;
    }
}
