<?php

declare(strict_types=1);

/** Thrown by the exit builtin and caught by the main loop. */
final class ExitRequest extends Exception
{
    public function __construct(public readonly int $status)
    {
        parent::__construct("exit {$status}");
    }
}

/** Looks through the directories in PATH. */
final class PathSearch
{
    /** @return list<string> */
    private static function directories(): array
    {
        $path = getenv('PATH');
        return array_values(array_filter(explode(PATH_SEPARATOR, $path === false ? '' : $path), 'strlen'));
    }

    public static function isExecutableFile(string $path): bool
    {
        return is_file($path) && is_executable($path);
    }

    /** Full path of the first executable called $name in PATH, or null. */
    public static function find(string $name): ?string
    {
        foreach (self::directories() as $directory) {
            $candidate = $directory . DIRECTORY_SEPARATOR . $name;
            if (self::isExecutableFile($candidate)) {
                return $candidate;
            }
        }
        return null;
    }

    /** @return list<string> */
    public static function startingWith(string $prefix): array
    {
        $names = [];
        foreach (self::directories() as $directory) {
            $entries = is_dir($directory) ? @scandir($directory) : false;
            if ($entries === false) {
                continue; // PATH often lists directories that don't exist
            }
            foreach ($entries as $entry) {
                if ($entry !== '.' && $entry !== '..' && str_starts_with($entry, $prefix)
                    && self::isExecutableFile($directory . DIRECTORY_SEPARATOR . $entry)) {
                    $names[] = $entry;
                }
            }
        }
        return $names;
    }
}

final class Builtins
{
    public const NAMES = ['cd', 'complete', 'declare', 'echo', 'exit', 'history', 'jobs', 'pwd', 'type'];

    public function __construct(private readonly Shell $shell)
    {
    }

    public static function isBuiltin(string $name): bool
    {
        return in_array($name, self::NAMES, true);
    }

    /** Where running $name would land: a PATH search, unless it contains a slash. */
    public function locate(string $name): ?string
    {
        if (!str_contains($name, '/')) {
            return PathSearch::find($name);
        }
        $path = $this->shell->resolve($name);
        return PathSearch::isExecutableFile($path) ? $path : null;
    }

    /** @param list<string> $argv */
    public function run(array $argv, Output $out, Output $err): void
    {
        $args = array_slice($argv, 1);
        match ($argv[0]) {
            'echo' => $out->write(implode(' ', $args) . "\n"),
            'exit' => throw new ExitRequest(self::exitStatus($args)),
            'pwd' => $out->write($this->shell->cwd . "\n"),
            'cd' => $this->cd($args, $err),
            'type' => $this->type($args, $out, $err),
            'history' => $this->history($args, $out, $err),
            'jobs' => $this->shell->jobs->report($out, true),
            'complete' => $this->complete($args, $out, $err),
            'declare' => $this->declareVariables($args, $out, $err),
        };
    }

    /** @param list<string> $args */
    private static function exitStatus(array $args): int
    {
        if ($args === []) {
            return 0;
        }
        return preg_match('/^-?\d+$/', $args[0]) === 1 ? (int) $args[0] : 2;
    }

    /** @param list<string> $names */
    private function type(array $names, Output $out, Output $err): void
    {
        foreach ($names as $name) {
            if (self::isBuiltin($name)) {
                $out->write("{$name} is a shell builtin\n");
            } elseif (($location = $this->locate($name)) !== null) {
                $out->write("{$name} is {$location}\n");
            } else {
                $err->write("{$name}: not found\n");
            }
        }
    }

    /** @param list<string> $args */
    private function cd(array $args, Output $err): void
    {
        $target = $args[0] ?? $this->shell->variable('HOME');
        if ($target === null) {
            $err->write("cd: HOME not set\n");
            return;
        }
        // Lexical normalisation rather than realpath(), so pwd shows the path the user
        // went through.
        $directory = $this->shell->resolve($target);
        if (is_dir($directory)) {
            $this->shell->changeDirectory($directory);
        } elseif (file_exists($directory)) {
            $err->write("cd: {$target}: Not a directory\n");
        } else {
            $err->write("cd: {$target}: No such file or directory\n");
        }
    }

    /** @param list<string> $args */
    private function history(array $args, Output $out, Output $err): void
    {
        $history = $this->shell->history;
        if ($args === []) {
            $out->write($history->format(count($history->entries)));
            return;
        }
        $option = $args[0];
        if (in_array($option, ['-r', '-w', '-a'], true)) {
            $histfile = getenv('HISTFILE');
            $file = $args[1] ?? ($histfile === false ? null : $histfile);
            if ($file === null) {
                $err->write("history: {$option}: needs a file name\n");
                return;
            }
            $path = $this->shell->resolve($file);
            try {
                match ($option) {
                    '-r' => $history->readFrom($path),
                    '-w' => $history->writeTo($path),
                    '-a' => $history->appendUnsavedTo($path),
                };
            } catch (RuntimeException $e) {
                $err->write("history: {$file}: {$e->getMessage()}\n");
            }
        } elseif ($option === '-c') {
            $history->clear();
        } elseif (ctype_digit($option)) {
            $out->write($history->format((int) $option));
        } else {
            $err->write("history: {$option}: numeric argument required\n");
        }
    }

    /** @param list<string> $args */
    private function complete(array $args, Output $out, Output $err): void
    {
        $scripts = &$this->shell->completionScripts;
        $option = $args[0] ?? '-p';
        $names = array_slice($args, 1);
        switch ($option) {
            case '-C':
                if (count($names) < 2) {
                    $err->write("complete: usage: complete -C script name [name ...]\n");
                    return;
                }
                foreach (array_slice($names, 1) as $name) {
                    $scripts[$name] = $names[0];
                }
                break;
            case '-r':
                if ($names === []) {
                    $scripts = [];
                }
                foreach ($names as $name) {
                    unset($scripts[$name]);
                }
                break;
            case '-p':
                if ($names === []) {
                    $names = array_map('strval', array_keys($scripts));
                    sort($names, SORT_STRING);
                }
                foreach ($names as $name) {
                    if (array_key_exists($name, $scripts)) {
                        $out->write("complete -C '{$scripts[$name]}' {$name}\n");
                    } else {
                        $err->write("complete: {$name}: no completion specification\n");
                    }
                }
                break;
            default:
                $err->write("complete: {$option}: invalid option\n");
        }
    }

    /** @param list<string> $args */
    private function declareVariables(array $args, Output $out, Output $err): void
    {
        $variables = &$this->shell->variables;
        if ($args === [] || $args === ['-p']) {
            $names = array_map('strval', array_keys($variables));
            sort($names, SORT_STRING);
            foreach ($names as $name) {
                $this->describe($name, $out, $err);
            }
        } elseif ($args[0] === '-p') {
            foreach (array_slice($args, 1) as $name) {
                $this->describe($name, $out, $err);
            }
        } else {
            foreach ($args as $assignment) {
                $equals = strpos($assignment, '=');
                $name = $equals === false ? $assignment : substr($assignment, 0, $equals);
                if (!Parser::isValidName($name)) {
                    $err->write("declare: `{$assignment}': not a valid identifier\n");
                } elseif ($equals !== false) {
                    $variables[$name] = substr($assignment, $equals + 1);
                } elseif (!array_key_exists($name, $variables)) {
                    $variables[$name] = null; // declared, but with no value yet
                }
            }
        }
    }

    private function describe(string $name, Output $out, Output $err): void
    {
        $variables = $this->shell->variables;
        $env = getenv($name);
        if (array_key_exists($name, $variables)) {
            $value = $variables[$name];
            $out->write("declare -- {$name}" . ($value === null ? '' : '="' . self::escape($value) . '"') . "\n");
        } elseif ($env !== false) {
            $out->write("declare -x {$name}=\"" . self::escape($env) . "\"\n");
        } else {
            $err->write("declare: {$name}: not found\n");
        }
    }

    private static function escape(string $value): string
    {
        return (string) preg_replace('/([\\\\"$`])/', '\\\\$1', $value);
    }
}
