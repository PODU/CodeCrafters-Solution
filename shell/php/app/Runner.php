<?php

declare(strict_types=1);

/** A started program. PHP only learns that it exited by asking, so it asks lazily. */
final class Program
{
    private bool $done = false;
    public readonly int $pid;

    /** @param resource $process */
    public function __construct(private $process)
    {
        $this->pid = (int) proc_get_status($process)['pid'];
    }

    public function isDone(): bool
    {
        if (!$this->done && !proc_get_status($this->process)['running']) {
            $this->done = true;
            proc_close($this->process); // already exited, so this doesn't block
        }
        return $this->done;
    }

    public function terminate(): void
    {
        if (!$this->isDone()) {
            proc_terminate($this->process, 15);
            while (!$this->isDone()) {
                usleep(1000);
            }
        }
    }
}

/** Everything started for one line. Its fate is decided by the last command. */
final class Pipeline
{
    private const STRAGGLER_GRACE_SECONDS = 0.2;

    /** @param list<Program> $programs */
    public function __construct(private readonly array $programs, private readonly ?Program $last)
    {
    }

    public function isFinished(): bool
    {
        return $this->last === null || $this->last->isDone();
    }

    public function wait(): void
    {
        while (!$this->isFinished()) {
            usleep(2000);
        }
        // `tail -f f | head -n 5` would hang if we waited for tail, which only notices
        // that head is gone on its next write. So the rest get a moment, then stop.
        $deadline = microtime(true) + self::STRAGGLER_GRACE_SECONDS;
        while (microtime(true) < $deadline && !$this->allDone()) {
            usleep(2000);
        }
        $this->stopStragglers();
    }

    private function allDone(): bool
    {
        foreach ($this->programs as $program) {
            if (!$program->isDone()) {
                return false;
            }
        }
        return true;
    }

    public function stopStragglers(): void
    {
        foreach ($this->programs as $program) {
            $program->terminate();
        }
    }

    /** `[1] 1234` shows the last program, or the shell itself for an all-builtin job. */
    public function pid(): int
    {
        $program = $this->last ?? ($this->programs === [] ? null : $this->programs[count($this->programs) - 1]);
        return $program?->pid ?? getmypid();
    }
}

/** Starts programs and builtins and connects them with pipes. */
final class Runner
{
    // In a pipeline each part is really a subshell, so these can't affect the shell.
    private const ONLY_MEANINGFUL_IN_THE_SHELL = ['cd', 'exit'];

    public function __construct(private readonly Shell $shell, private readonly Builtins $builtins)
    {
    }

    /** @param list<Command> $commands */
    public function start(array $commands, bool $background): Pipeline
    {
        $count = count($commands);
        $targets = array_map(fn (Command $c): ?array => $this->openRedirections($c), $commands);
        $isProgram = [];
        $stdinPipes = array_fill(0, $count, null);
        $stdoutPipes = array_fill(0, $count, null);
        $programs = [];
        $last = null;

        // Start the programs first, so that everything has a stdin to write to below.
        foreach ($commands as $i => $command) {
            $executable = $targets[$i] !== null ? $this->programFor($command) : null;
            $isProgram[$i] = false;
            if ($executable === null) {
                continue;
            }
            $previousIsProgram = $i > 0 && $isProgram[$i - 1];
            $stdin = match (true) {
                $i === 0 => $background ? ['file', '/dev/null', 'r'] : STDIN,
                $previousIsProgram => $stdoutPipes[$i - 1] ?? ['file', '/dev/null', 'r'],
                default => ['pipe', 'r'],
            };
            // Our own stdout and stderr go in as fresh copies. Handing over STDOUT itself
            // would make PHP first seek the descriptor to where it thinks STDOUT is, and
            // when that's a file, whatever the programs wrote meanwhile gets overwritten.
            $inherited = [];
            $spec = [
                0 => $stdin,
                1 => isset($targets[$i][1]) ? ['file', $targets[$i][1], 'a'] : ($i < $count - 1 ? ['pipe', 'w'] : $inherited[] = fopen('php://fd/1', 'w')),
                2 => isset($targets[$i][2]) ? ['file', $targets[$i][2], 'a'] : $inherited[] = fopen('php://fd/2', 'w'),
            ];
            // An array command is exec'd directly (no sh), and argv[0] stays as typed.
            $process = @proc_open($command->argv, $spec, $pipes, $this->shell->cwd);
            array_map('fclose', $inherited);
            if ($previousIsProgram && $stdoutPipes[$i - 1] !== null) {
                fclose($stdoutPipes[$i - 1]); // the child has its own copy now
                $stdoutPipes[$i - 1] = null;
            }
            if ($process === false) {
                fwrite(STDERR, "{$command->argv[0]}: could not start\n");
                continue;
            }
            $isProgram[$i] = true;
            $stdinPipes[$i] = $pipes[0] ?? null;
            $stdoutPipes[$i] = $pipes[1] ?? null;
            $program = new Program($process);
            $programs[] = $program;
            if ($i === $count - 1) {
                $last = $program;
            }
        }

        // Then the builtins and unknown commands, one after another. Their output is
        // small, so it's collected and handed to the next command in one go.
        $inline = $count === 1 && !$background;
        foreach ($commands as $i => $command) {
            if ($isProgram[$i]) {
                continue;
            }
            if ($i > 0 && $stdoutPipes[$i - 1] !== null) {
                // Builtins never read stdin. Closing the pipe makes the writer get
                // SIGPIPE, which is how `ls | type exit` stays quiet.
                fclose($stdoutPipes[$i - 1]);
                $stdoutPipes[$i - 1] = null;
            }
            $buffer = $i < $count - 1 ? new BufferOutput() : null;
            $this->runInternally($command, $targets[$i], $buffer, !$inline);
            $next = $stdinPipes[$i + 1] ?? null;
            if ($next !== null) {
                if ($buffer !== null) {
                    @fwrite($next, $buffer->text);
                }
                fclose($next);
                $stdinPipes[$i + 1] = null;
            }
        }
        return new Pipeline($programs, $last);
    }

    private function programFor(Command $command): ?string
    {
        if ($command->argv === [] || Builtins::isBuiltin($command->argv[0])) {
            return null;
        }
        return $this->builtins->locate($command->argv[0]);
    }

    /**
     * Creates or truncates every target up front, like a shell does before running
     * anything. After that every writer appends, so `cmd > f 2> f` doesn't overwrite
     * itself. Returns [fd => path], or null after complaining.
     *
     * @return array<int, string>|null
     */
    private function openRedirections(Command $command): ?array
    {
        $targets = [];
        foreach ($command->redirections as $redirection) {
            $path = $this->shell->resolve($redirection->target);
            $handle = is_dir($path) ? false : @fopen($path, $redirection->append ? 'a' : 'w');
            if ($handle === false) {
                $reason = match (true) {
                    is_dir($path) => 'Is a directory',
                    is_dir(dirname($path)) => 'Permission denied',
                    default => 'No such file or directory',
                };
                fwrite(STDERR, "{$redirection->target}: {$reason}\n");
                return null;
            }
            fclose($handle);
            $targets[$redirection->fd] = $path;
        }
        return $targets;
    }

    /**
     * Runs a builtin, or reports an unknown command, which obeys 2> just the same.
     *
     * @param array<int, string>|null $targets
     */
    private function runInternally(Command $command, ?array $targets, ?BufferOutput $buffer, bool $inSubshell): void
    {
        if ($targets === null || $command->argv === []) {
            return;
        }
        $files = [];
        $open = static function (string $path) use (&$files): StreamOutput {
            $files[] = $handle = fopen($path, 'a');
            return new StreamOutput($handle);
        };
        $out = isset($targets[1]) ? $open($targets[1]) : ($buffer ?? new StreamOutput(STDOUT));
        $err = isset($targets[2]) ? $open($targets[2]) : new StreamOutput(STDERR);
        try {
            $name = $command->argv[0];
            if (!Builtins::isBuiltin($name)) {
                $err->write("{$name}: command not found\n");
            } elseif (!($inSubshell && in_array($name, self::ONLY_MEANINGFUL_IN_THE_SHELL, true))) {
                $this->builtins->run($command->argv, $out, $err);
            }
        } finally {
            foreach ($files as $handle) {
                fclose($handle);
            }
        }
    }
}

/** Background job bookkeeping. */
final class JobTable
{
    /** @var list<array{number: int, pipeline: Pipeline, command: string}> */
    private array $jobs = [];

    /** One above the newest job's number, so numbers free up as jobs finish. */
    public function add(Pipeline $pipeline, string $command): int
    {
        $number = $this->jobs === [] ? 1 : $this->jobs[count($this->jobs) - 1]['number'] + 1;
        $this->jobs[] = ['number' => $number, 'pipeline' => $pipeline, 'command' => $command];
        return $number;
    }

    /** Prints finished jobs, and running ones too for the jobs builtin, then forgets the finished. */
    public function report(Output $out, bool $includeRunning): void
    {
        $remaining = [];
        $total = count($this->jobs);
        foreach ($this->jobs as $i => $job) {
            $marker = match ($total - 1 - $i) {
                0 => '+',
                1 => '-',
                default => ' ',
            };
            if ($job['pipeline']->isFinished()) {
                $out->write(sprintf("[%d]%s  %-24s%s\n", $job['number'], $marker, 'Done', $job['command']));
                $job['pipeline']->stopStragglers();
            } else {
                if ($includeRunning) {
                    $out->write(sprintf("[%d]%s  %-24s%s &\n", $job['number'], $marker, 'Running', $job['command']));
                }
                $remaining[] = $job;
            }
        }
        $this->jobs = $remaining;
    }
}
