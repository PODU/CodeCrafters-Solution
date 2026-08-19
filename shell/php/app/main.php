<?php

declare(strict_types=1);

error_reporting(E_ALL);
ini_set('display_errors', 'stderr'); // never mix warnings into the terminal output

require_once __DIR__ . '/Output.php';
require_once __DIR__ . '/Parser.php';
require_once __DIR__ . '/History.php';
require_once __DIR__ . '/Builtins.php';
require_once __DIR__ . '/Runner.php';
require_once __DIR__ . '/Completer.php';
require_once __DIR__ . '/Editor.php';

/** The read-eval-print loop, plus the state that builtins are allowed to change. */
final class Shell
{
    private const PROMPT = '$ ';

    public readonly History $history;
    public readonly JobTable $jobs;
    /** @var array<string, ?string> a null value means declared without a value */
    public array $variables = [];
    /** @var array<string, string> */
    public array $completionScripts = [];
    public string $cwd;

    private readonly Builtins $builtins;
    private readonly Runner $runner;
    private readonly LineEditor $editor;

    public function __construct()
    {
        $this->history = new History();
        $this->jobs = new JobTable();
        $this->cwd = (string) getcwd();
        $this->builtins = new Builtins($this);
        $this->runner = new Runner($this, $this->builtins);
        $this->editor = new LineEditor($this->history, new Completer($this));
    }

    public function run(): int
    {
        $historyFile = getenv('HISTFILE');
        if ($historyFile !== false) {
            $this->history->loadAtStartup($this->resolve($historyFile));
        }

        $status = 0;
        $stdout = new StreamOutput(STDOUT);
        try {
            while (true) {
                $this->jobs->report($stdout, false);
                $line = $this->editor->readLine(self::PROMPT);
                if ($line === null) {
                    break;
                }
                if (trim($line) === '') {
                    continue;
                }
                $this->history->add($line);
                $this->execute($line);
            }
        } catch (ExitRequest $exit) {
            $status = $exit->status;
        }

        if ($historyFile !== false) {
            try {
                $this->history->appendUnsavedTo($this->resolve($historyFile));
            } catch (RuntimeException) {
                // on the way out there's nobody left to tell
            }
        }
        return $status;
    }

    private function execute(string $line): void
    {
        try {
            $parsed = Parser::parse($line, fn (string $name): ?string => $this->variable($name));
        } catch (ShellSyntaxError $e) {
            fwrite(STDERR, $e->getMessage() . "\n");
            return;
        }
        if ($parsed->commands === []) {
            return;
        }
        $pipeline = $this->runner->start($parsed->commands, $parsed->background);
        if ($parsed->background) {
            $command = trim(substr(trim($line), 0, -1));
            $number = $this->jobs->add($pipeline, $command);
            fwrite(STDOUT, "[{$number}] {$pipeline->pid()}\n");
        } else {
            $pipeline->wait();
        }
    }

    /** Shell variables win, then the environment. */
    public function variable(string $name): ?string
    {
        if (isset($this->variables[$name])) {
            return $this->variables[$name];
        }
        $value = getenv($name);
        return $value === false ? null : $value;
    }

    /** An absolute, lexically normalised path. Symlinks are left alone, unlike realpath(). */
    public function resolve(string $path): string
    {
        $absolute = str_starts_with($path, '/') ? $path : $this->cwd . '/' . $path;
        $parts = [];
        foreach (explode('/', $absolute) as $part) {
            if ($part === '' || $part === '.') {
                continue;
            }
            if ($part === '..') {
                array_pop($parts);
            } else {
                $parts[] = $part;
            }
        }
        return '/' . implode('/', $parts);
    }

    public function changeDirectory(string $directory): void
    {
        $this->cwd = $directory;
        chdir($directory);
    }
}

if (function_exists('pcntl_async_signals')) {
    // Ctrl-C goes to the whole foreground process group. It should stop the running
    // command and leave the shell alone. PHP's CLI ignores SIGPIPE, which children
    // would inherit; a handler instead resets to the default on exec.
    pcntl_async_signals(true);
    pcntl_signal(SIGINT, static function (): void {
    });
    pcntl_signal(SIGPIPE, static function (): void {
    });
}

exit((new Shell())->run());
