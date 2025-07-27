import * as path from "node:path";
import { Builtins, ExitRequest } from "./builtins.ts";
import { Completer } from "./completer.ts";
import { LineEditor } from "./editor.ts";
import { History } from "./history.ts";
import { STDERR, STDOUT } from "./output.ts";
import { parse, ShellSyntaxError } from "./parser.ts";
import { JobTable, Runner } from "./runner.ts";

const PROMPT = "$ ";

/** The read-eval-print loop, plus the state that builtins are allowed to change. */
export class Shell {
  readonly history = new History();
  readonly jobs = new JobTable();
  readonly variables = new Map<string, string | null>(); // null: declared without a value
  readonly completionScripts = new Map<string, string>();
  cwd = process.cwd();

  private readonly builtins = new Builtins(this);
  private readonly runner = new Runner(this, this.builtins);
  private readonly editor = new LineEditor(this.history, new Completer(this));

  async run(): Promise<number> {
    const historyFile = process.env.HISTFILE;
    if (historyFile !== undefined) this.history.loadAtStartup(this.resolve(historyFile));

    let status = 0;
    try {
      while (true) {
        this.jobs.report(STDOUT, false);
        const line = await this.editor.readLine(PROMPT);
        if (line === undefined) break;
        if (line.trim() === "") continue;
        this.history.add(line);
        await this.execute(line);
      }
    } catch (e) {
      if (!(e instanceof ExitRequest)) throw e;
      status = e.status;
    }

    if (historyFile !== undefined) {
      try {
        this.history.appendUnsavedTo(this.resolve(historyFile));
      } catch {
        // on the way out there's nobody left to tell
      }
    }
    return status;
  }

  private async execute(line: string): Promise<void> {
    let parsed;
    try {
      parsed = parse(line, (name) => this.variable(name));
    } catch (e) {
      if (!(e instanceof ShellSyntaxError)) throw e;
      STDERR.write(e.message + "\n");
      return;
    }
    if (parsed.commands.length === 0) return;

    const pipeline = this.runner.start(parsed.commands, parsed.background);
    if (parsed.background) {
      const command = line.trim().slice(0, -1).trim();
      const number = this.jobs.add(pipeline, command);
      STDOUT.write(`[${number}] ${pipeline.pid()}\n`);
    } else {
      await pipeline.wait();
    }
  }

  /** Shell variables win, then the environment. */
  variable(name: string): string | undefined {
    return this.variables.get(name) ?? process.env[name];
  }

  resolve(file: string): string {
    return path.resolve(this.cwd, file);
  }

  changeDirectory(directory: string): void {
    this.cwd = directory;
    process.chdir(directory);
  }
}
