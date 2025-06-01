const { spawn } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const { BUILTINS } = require("./builtins");
const { FdOutput, NullOutput, STDERR, STDOUT, StreamOutput } = require("./output");

const STRAGGLER_GRACE_MS = 200;

// In a pipeline each part is really a subshell, so these can't affect the shell.
const SHELL_ONLY = new Set(["cd", "exit"]);

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** A started program and a promise that settles once it has exited (or failed to start). */
class Program {
  done = false;

  constructor(child) {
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
class Pipeline {

  constructor(programs, last) {
    this.programs = programs;
    this.last = last;
  }

  isFinished() {
    return this.last === undefined || this.last.done;
  }

  async wait() {
    if (this.last) await this.last.exited;
    // `tail -f f | head -n 5` would hang if we waited for tail, which only notices that
    // head is gone on its next write. So the rest get a moment, then they're stopped.
    await Promise.race([Promise.all(this.programs.map((p) => p.exited)), sleep(STRAGGLER_GRACE_MS)]);
    this.stopStragglers();
  }

  stopStragglers() {
    for (const program of this.programs) {
      if (!program.done) program.child.kill("SIGTERM");
    }
  }

  /** `[1] 1234` shows the last program, or the shell itself for an all-builtin job. */
  pid() {
    const program = this.last ?? this.programs[this.programs.length - 1];
    return program?.child.pid ?? process.pid;
  }
}

class Runner {

  constructor(shell, builtins) {
    this.shell = shell;
    this.builtins = builtins;
  }

  start(commands, background) {
    const count = commands.length;
    // targets[i] is { stdout?, stderr? } (file paths), or undefined if a redirection failed.
    const targets = commands.map((command) => this.openRedirections(command));
    const executables = commands.map((command, i) =>
      targets[i] !== undefined && command.argv.length > 0 && !BUILTINS.has(command.argv[0])
        ? this.builtins.locate(command.argv[0])
        : undefined,
    );
    const children = new Array(count).fill(undefined);
    const programs = [];

    // Start the programs first, so that everything has a stdin to write to below.
    for (let i = 0; i < count; i++) {
      const executable = executables[i];
      const target = targets[i];
      if (executable === undefined || target === undefined) continue;
      const previous = i > 0 ? children[i - 1] : undefined;
      const stdin =
        i === 0 ? (background ? "ignore" : "inherit") : previous ? (previous.stdout ?? "ignore") : "pipe";
      const opened = [];
      const openForAppend = (file) => {
        const fd = fs.openSync(file, "a");
        opened.push(fd);
        return fd;
      };
      const stdio = [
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
      // The child has its own copy of the previous program's output now.
      previous?.stdout?.destroy();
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
      const sink =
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
  openRedirections(command) {
    const targets = {};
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
  runInternally(command, targets, sink, inSubshell) {
    if (targets === undefined || command.argv.length === 0) {
      sink?.close();
      return;
    }
    const name = command.argv[0];
    const out = targets.stdout !== undefined ? new FdOutput(fs.openSync(targets.stdout, "a"), true) : sink ?? STDOUT;
    const err = targets.stderr !== undefined ? new FdOutput(fs.openSync(targets.stderr, "a"), true) : STDERR;
    try {
      if (!BUILTINS.has(name)) err.write(`${name}: command not found\n`);
      else if (!(inSubshell && SHELL_ONLY.has(name))) this.builtins.run(command.argv, out, err);
    } finally {
      out.close();
      err.close();
      if (sink !== undefined && sink !== out) sink.close();
    }
  }
}

function describeOpenFailure(file) {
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

class JobTable {
  jobs = [];

  /** One above the newest job's number, so numbers free up as jobs finish. */
  add(pipeline, command) {
    const number = this.jobs.length === 0 ? 1 : this.jobs[this.jobs.length - 1].number + 1;
    this.jobs.push({ number, pipeline, command });
    return number;
  }

  /** Prints finished jobs (and running ones too, for the jobs builtin), then forgets the finished. */
  report(out, includeRunning) {
    const remaining = [];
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

module.exports = { Pipeline, Runner, JobTable };
