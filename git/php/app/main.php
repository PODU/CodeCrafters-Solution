<?php

declare(strict_types=1);

error_reporting(E_ALL);

require_once __DIR__ . '/Repository.php';
require_once __DIR__ . '/Trees.php';
require_once __DIR__ . '/Commits.php';
require_once __DIR__ . '/Clone.php';

function printTree(GitObject $tree, bool $namesOnly): void
{
    $out = '';
    foreach (Trees::parse($tree->content) as $entry) {
        if ($namesOnly) {
            $out .= "{$entry->name}\n";
        } else {
            // The stored mode for a directory is 40000, but ls-tree pads it to six digits.
            $out .= str_pad($entry->mode, 6, '0', STR_PAD_LEFT) . " {$entry->type()} {$entry->hash}\t{$entry->name}\n";
        }
    }
    fwrite(STDOUT, $out);
}

function catFile(Repository $repository, string $flag, string $hash): void
{
    $object = $repository->read($hash);
    match ($flag) {
        '-t' => fwrite(STDOUT, "{$object->type}\n"),
        '-s' => fwrite(STDOUT, strlen($object->content) . "\n"),
        // No newline of our own: blob contents come out exactly as stored.
        '-p' => $object->type === 'tree' ? printTree($object, false) : fwrite(STDOUT, $object->content),
        default => throw new GitError("unknown cat-file option {$flag}"),
    };
}

/**
 * commit-tree <tree> [-p <parent>]... -m <message>
 * @param list<string> $args
 */
function commitTree(Repository $repository, array $args): void
{
    $tree = $args[0] ?? throw new GitError('commit-tree needs a tree');
    $parents = [];
    $messages = [];
    for ($i = 1; $i < count($args); $i++) {
        if ($args[$i] === '-p' || $args[$i] === '-m') {
            $value = $args[$i + 1] ?? throw new GitError("{$args[$i]} needs a value");
            if ($args[$i] === '-p') {
                $parents[] = $value;
            } else {
                $messages[] = $value;
            }
            $i++;
        }
    }
    // Several -m flags become separate paragraphs, the way git does it.
    fwrite(STDOUT, Commits::commit($repository, $tree, $parents, implode("\n\n", $messages)) . "\n");
}

/** @param list<string> $args */
function main(array $args): int
{
    if ($args === []) {
        fwrite(STDERR, "usage: ./your_program.sh <command> [<args>]\n");
        return 1;
    }
    $repository = new Repository((string) getcwd());
    $command = array_shift($args);
    $last = $args === [] ? '' : $args[count($args) - 1];

    switch ($command) {
        case 'init':
            $repository->init('main');
            fwrite(STDOUT, "Initialized git directory\n");
            break;
        case 'cat-file':
            catFile($repository, $args[0] ?? '', $args[1] ?? '');
            break;
        case 'hash-object':
            $content = @file_get_contents($last);
            if ($content === false) {
                throw new GitError("could not open '{$last}' for reading");
            }
            $hash = ($args[0] ?? '') === '-w' ? $repository->write('blob', $content) : Repository::hash('blob', $content);
            fwrite(STDOUT, "{$hash}\n");
            break;
        case 'ls-tree':
            $tree = $repository->read($last);
            if ($tree->type !== 'tree') {
                throw new GitError('not a tree object');
            }
            printTree($tree, ($args[0] ?? '') === '--name-only');
            break;
        case 'write-tree':
            // An empty work tree still has a tree: the empty one, as in git.
            $hash = Trees::write($repository, $repository->workTree) ?? $repository->write('tree', '');
            fwrite(STDOUT, "{$hash}\n");
            break;
        case 'commit-tree':
            commitTree($repository, $args);
            break;
        case 'clone':
            $url = $args[0] ?? throw new GitError('clone needs a repository URL');
            $target = $args[1] ?? GitClone::defaultDirectoryFor($url);
            (new GitClone($url))->into($target);
            break;
        default:
            fwrite(STDERR, "Unknown command: {$command}\n");
            return 1;
    }
    return 0;
}

try {
    exit(main(array_slice($argv, 1)));
} catch (GitError $e) {
    fwrite(STDERR, "fatal: {$e->getMessage()}\n");
    exit(128); // what git itself exits with on fatal errors
}
