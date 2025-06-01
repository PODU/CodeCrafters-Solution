const path = require("node:path");
const { Builtins, ExitRequest } = require("./builtins");
const { Completer } = require("./completer");
const { LineEditor } = require("./editor");
const { History } = require("./history");
const { STDERR, STDOUT } = require("./output");
const { parse, ShellSyntaxError } = require("./parser");
const { JobTable, Runner } = require("./runner");

const PROMPT = "$ ";

/** The read-eval-print loop, plus the state that builtins are allowed to change. */
class Shell {
  history = new History();
  jobs = new JobTable();
  variables = new Map(); // null: declared without a value
  completionScripts = new Map();
  cwd = process.cwd();

  builtins = new Builtins(this);
  runner = new Runner(this, this.builtins);
  editor = new LineEditor(this.history, new Completer(this));

  async run() {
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

  async execute(line) {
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
  variable(name) {
    return this.variables.get(name) ?? process.env[name];
  }

  resolve(file) {
    return path.resolve(this.cwd, file);
  }

  changeDirectory(directory) {
    this.cwd = directory;
    process.chdir(directory);
  }
}

module.exports = { Shell };
