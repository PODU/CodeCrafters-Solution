import { spawn, type ChildProcess, type StdioOptions } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import type { Readable, Writable } from "node:stream";
import { BUILTINS, type Builtins } from "./builtins.ts";
import { FdOutput, NullOutput, STDERR, STDOUT, StreamOutput, type Output } from "./output.ts";
import type { Command } from "./parser.ts";
import type { Shell } from "./shell.ts";

const STRAGGLER_GRACE_MS = 200;

// In a pipeline each part is really a subshell, so these can't affect the shell.
const ONLY_MEANINGFUL_IN_THE_SHELL = new Set(["cd", "exit"]);

/** Where a command's output goes. Undefined means "wherever the pipeline sends it". */
interface Targets {
  stdout?: string;
  stderr?: string;
}

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

/** A started program and a promise that settles once it has exited (or failed to start). */
class Program {
  readonly child: ChildProcess;
  readonly exited: Promise<void>;
  done = false;

  constructor(child: ChildProcess) {
    this.child = child;
    this.exited = new Promise((resolve) => {
      const finish = () => {
        this.done = true;
        resolve();
      };
      child.once("exit", finish);
      child.once("error", (e) => {
        STDERR.write(`${child.spawnargs[0]}: ${e.message}\n`);
        finish();
      });
    });
  }
}

/** Everything started for one line. Its fate is decided by the last command. */
export class Pipeline {
  private readonly programs: Program[];
  private readonly last: Program | undefined;

  constructor(programs: Program[], last: Program | undefined) {
    this.programs = programs;
    this.last = last;
  }

  isFinished(): boolean {
    return this.last === undefined || this.last.done;
  }

  async wait(): Promise<void> {
    if (this.last) await this.last.exited;
    // `tail -f f | head -n 5` would hang if we waited for tail, which only notices that
    // head is gone on its next write. So the rest get a moment, then they're stopped.
    await Promise.race([Promise.all(this.programs.map((p) => p.exited)), sleep(STRAGGLER_GRACE_MS)]);
    this.stopStragglers();
  }

  stopStragglers(): void {
    for (const program of this.programs) {
      if (!program.done) program.child.kill("SIGTERM");
    }
  }

  /** `[1] 1234` shows the last program, or the shell itself for an all-builtin job. */
  pid(): number {
    const program = this.last ?? this.programs[this.programs.length - 1];
    return program?.child.pid ?? process.pid;
  }
}

export class Runner {
  private readonly shell: Shell;
  private readonly builtins: Builtins;

  constructor(shell: Shell, builtins: Builtins) {
    this.shell = shell;
    this.builtins = builtins;
  }

  start(commands: Command[], background: boolean): Pipeline {
    const count = commands.length;
    const targets = commands.map((command) => this.openRedirections(command));
    const executables = commands.map((command, i) =>
      targets[i] !== undefined && command.argv.length > 0 && !BUILTINS.has(command.argv[0])
        ? this.builtins.locate(command.argv[0])
        : undefined,
    );
    const children: (ChildProcess | undefined)[] = new Array(count).fill(undefined);
    const programs: Program[] = [];

    // Start the programs first, so that everything has a stdin to write to below.
    for (let i = 0; i < count; i++) {
      const executable = executables[i];
      const target = targets[i];
      if (executable === undefined || target === undefined) continue;
      const previous = i > 0 ? children[i - 1] : undefined;
      // Bun can't hand a stream to spawn as stdio, so a program's output is relayed below.
      const stdin = i === 0 ? (background ? "ignore" : "inherit") : "pipe";
      const opened: number[] = [];
      const openForAppend = (file: string) => {
        const fd = fs.openSync(file, "a");
        opened.push(fd);
        return fd;
      };
      const stdio: StdioOptions = [
        stdin,
        target.stdout !== undefined ? openForAppend(target.stdout) : i < count - 1 ? "pipe" : "inherit",
        target.stderr !== undefined ? openForAppend(target.stderr) : "inherit",
      ];
      // argv[0] stays as typed, so the program sees its own short name.
      const child = spawn(executable, commands[i].argv.slice(1), {
        argv0: commands[i].argv[0],
        cwd: this.shell.cwd,
        stdio,
      });
      opened.forEach((fd) => fs.closeSync(fd));
      if (previous && child.stdin) {
        if (previous.stdout) relay(previous.stdout, child.stdin);
        else child.stdin.end(); // its output went to a file
      }
      children[i] = child;
      programs.push(new Program(child));
    }

    // Then the builtins (and unknown commands), which run to completion right away.
    const inline = count === 1 && !background;
    for (let i = 0; i < count; i++) {
      if (children[i] !== undefined) continue;
      // Builtins never read stdin. Dropping the previous program's output makes it get
      // SIGPIPE, which is how `ls | type exit` stays quiet.
      children[i - 1]?.stdout?.destroy();
      const next = children[i + 1];
      const sink: Output | undefined =
        i === count - 1 ? undefined : next?.stdin ? new StreamOutput(next.stdin) : new NullOutput();
      this.runInternally(commands[i], targets[i], sink, !inline);
    }

    const last = children[count - 1];
    return new Pipeline(programs, last ? programs[programs.length - 1] : undefined);
  }

  /**
   * Creates or truncates every target up front, like a shell does before running anything.
   * After that every writer appends, so `cmd > f 2> f` doesn't overwrite itself.
   * Returns undefined, after complaining, if a target can't be opened.
   */
  private openRedirections(command: Command): Targets | undefined {
    const targets: Targets = {};
    for (const redirection of command.redirections) {
      const file = this.shell.resolve(redirection.target);
      try {
        fs.closeSync(fs.openSync(file, redirection.append ? "a" : "w"));
      } catch {
        STDERR.write(`${redirection.target}: ${describeOpenFailure(file)}\n`);
        return undefined;
      }
      if (redirection.fd === 2) targets.stderr = file;
      else targets.stdout = file;
    }
    return targets;
  }

  /** Runs a builtin, or reports an unknown command, which obeys 2> just the same. */
  private runInternally(command: Command, targets: Targets | undefined, sink: Output | undefined, inSubshell: boolean) {
    if (targets === undefined || command.argv.length === 0) {
      sink?.close();
      return;
    }
    const name = command.argv[0];
    const out = targets.stdout !== undefined ? new FdOutput(fs.openSync(targets.stdout, "a"), true) : sink ?? STDOUT;
    const err = targets.stderr !== undefined ? new FdOutput(fs.openSync(targets.stderr, "a"), true) : STDERR;
    try {
      if (!BUILTINS.has(name)) err.write(`${name}: command not found\n`);
      else if (!(inSubshell && ONLY_MEANINGFUL_IN_THE_SHELL.has(name))) this.builtins.run(command.argv, out, err);
    } finally {
      out.close();
      err.close();
      if (sink !== undefined && sink !== out) sink.close();
    }
  }
}

/**
 * Copies one program's output into the next one's input. Once the reader is gone,
 * the source is dropped too, so the writer gets SIGPIPE as with a real pipe.
 */
function relay(source: Readable, sink: Writable): void {
  source.pipe(sink);
  sink.on("error", () => source.destroy());
  sink.on("close", () => source.destroy());
}

function describeOpenFailure(file: string): string {
  try {
    if (fs.statSync(file).isDirectory()) return "Is a directory";
  } catch {
    // doesn't exist, so look at its directory
  }
  try {
    if (fs.statSync(path.dirname(file)).isDirectory()) return "Permission denied";
  } catch {
    // no directory either
  }
  return "No such file or directory";
}

type JobEntry = { number: number; pipeline: Pipeline; command: string };

export class JobTable {
  private jobs: JobEntry[] = [];

  /** One above the newest job's number, so numbers free up as jobs finish. */
  add(pipeline: Pipeline, command: string): number {
    const number = this.jobs.length === 0 ? 1 : this.jobs[this.jobs.length - 1].number + 1;
    this.jobs.push({ number, pipeline, command });
    return number;
  }

  /** Prints finished jobs (and running ones too, for the jobs builtin), then forgets the finished. */
  report(out: Output, includeRunning: boolean): void {
    const remaining: JobEntry[] = [];
    this.jobs.forEach((job, i) => {
      const fromNewest = this.jobs.length - 1 - i;
      const marker = fromNewest === 0 ? "+" : fromNewest === 1 ? "-" : " ";
      if (job.pipeline.isFinished()) {
        out.write(`[${job.number}]${marker}  ${"Done".padEnd(24)}${job.command}\n`);
        job.pipeline.stopStragglers();
      } else {
        if (includeRunning) out.write(`[${job.number}]${marker}  ${"Running".padEnd(24)}${job.command} &\n`);
        remaining.push(job);
      }
    });
    this.jobs = remaining;
  }
}
