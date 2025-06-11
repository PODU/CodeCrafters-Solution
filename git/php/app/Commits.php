<?php

declare(strict_types=1);

require_once __DIR__ . '/Repository.php';

/** Commit objects are plain text: headers, a blank line, then the message. */
final class Commits
{
    private const AUTHOR = 'CodeCrafters PHP <php@codecrafters.io>';

    /** @param list<string> $parents */
    public static function commit(Repository $repository, string $tree, array $parents, string $message): string
    {
        // Seconds since the epoch and the local UTC offset, like "1700000000 +0530".
        $now = time();
        $when = $now . ' ' . date('O', $now);
        $text = "tree {$tree}\n";
        foreach ($parents as $parent) {
            $text .= "parent {$parent}\n";
        }
        $author = self::AUTHOR;
        $text .= "author {$author} {$when}\ncommitter {$author} {$when}\n\n{$message}";
        if (!str_ends_with($text, "\n")) {
            $text .= "\n"; // git always ends the message with a newline
        }
        return $repository->write('commit', $text);
    }

    /** The tree a commit points to, from its first line: "tree <hash>". */
    public static function treeOf(Repository $repository, string $commitHash): string
    {
        $commit = $repository->read($commitHash);
        if ($commit->type !== 'commit') {
            throw new GitError("{$commitHash} is a {$commit->type}, not a commit");
        }
        $firstLine = strtok($commit->content, "\n");
        if ($firstLine === false || !str_starts_with($firstLine, 'tree ')) {
            throw new GitError("commit {$commitHash} has no tree");
        }
        return trim(substr($firstLine, 5));
    }
}
