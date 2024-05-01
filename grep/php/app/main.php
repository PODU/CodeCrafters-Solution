<?php

declare(strict_types=1);

require_once __DIR__ . '/Grep.php';

const USAGE = 'Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]';

function fail_usage(?string $message): never
{
    if ($message !== null) {
        fwrite(STDERR, "grep: $message\n");
    }
    fwrite(STDERR, USAGE . "\n");
    exit(2);
}

/** @param list<string> $args */
function main(array $args): int
{
    $options = new GrepOptions();
    $pattern = null;
    $files = [];
    $optionsOver = false;

    for ($i = 0; $i < count($args); $i++) {
        $arg = $args[$i];
        if ($optionsOver || !str_starts_with($arg, '-') || $arg === '-') {
            if ($pattern === null) {
                $pattern = $arg;
            } else {
                $files[] = $arg;
            }
        } elseif ($arg === '--') {
            $optionsOver = true;
        } elseif (str_starts_with($arg, '--color')) {
            $when = str_starts_with($arg, '--color=') ? substr($arg, strlen('--color=')) : 'auto';
            if (!in_array($when, ['always', 'never', 'auto'], true)) {
                fail_usage("invalid argument '$when' for '--color'");
            }
            $options->color = $when;
        } elseif ($arg === '-e' && $i + 1 < count($args)) {
            $pattern = $args[++$i];
        } else {
            // Short flags can be bunched together, as in -oE.
            foreach (str_split(substr($arg, 1)) as $flag) {
                match ($flag) {
                    'E' => null, // extended syntax is the only kind we speak
                    'o' => $options->onlyMatching = true,
                    'r' => $options->recursive = true,
                    default => fail_usage("invalid option -- '$flag'"),
                };
            }
        }
    }
    if ($pattern === null) {
        fail_usage(null);
    }

    try {
        $regex = Regex::compile($pattern);
    } catch (PatternError $e) {
        fwrite(STDERR, 'grep: ' . $e->getMessage() . "\n");
        return 2;
    }

    return (new Grep($regex, $options))->run($files);
}

exit(main(array_slice($argv, 1)));
