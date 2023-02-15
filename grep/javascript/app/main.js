const fs = require("node:fs");
const tty = require("node:tty");
const { Worker, isMainThread, parentPort, workerData } = require("node:worker_threads");
const { Grep } = require("./grep");
const { Regex, PatternError } = require("./regex");

const USAGE = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]";

function fail(message) {
  if (message) console.error(`grep: ${message}`);
  console.error(USAGE);
  process.exit(2);
}

function parseArgs(args) {
  const options = { onlyMatching: false, recursive: false, color: "never" };
  let pattern = null;
  const files = [];
  let optionsOver = false;

  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (optionsOver || !arg.startsWith("-") || arg === "-") {
      if (pattern === null) pattern = arg;
      else files.push(arg);
    } else if (arg === "--") {
      optionsOver = true;
    } else if (arg.startsWith("--color")) {
      const when = arg.startsWith("--color=") ? arg.slice("--color=".length) : "auto";
      if (!["always", "never", "auto"].includes(when)) {
        fail(`invalid argument '${when}' for '--color'`);
      }
      options.color = when;
    } else if (arg === "-e" && i + 1 < args.length) {
      pattern = args[++i];
    } else {
      // Short flags can be bunched together, as in -oE.
      for (const flag of arg.slice(1)) {
        if (flag === "E") continue; // extended syntax is the only kind we speak
        else if (flag === "o") options.onlyMatching = true;
        else if (flag === "r") options.recursive = true;
        else fail(`invalid option -- '${flag}'`);
      }
    }
  }
  if (pattern === null) fail();
  return { pattern, files, options };
}

/** fs.writeSync can write less than asked, or hit EAGAIN on a non-blocking pipe. */
function writeAll(fd, data) {
  let offset = 0;
  while (offset < data.length) {
    try {
      offset += fs.writeSync(fd, data, offset);
    } catch (e) {
      if (e.code !== "EAGAIN") throw e;
    }
  }
}

function main() {
  const { pattern, files, options } = parseArgs(process.argv.slice(2));
  try {
    new Regex(pattern);
  } catch (e) {
    if (!(e instanceof PatternError)) throw e;
    console.error(`grep: ${e.message}`);
    process.exit(2);
  }

  const highlight = options.color === "always" || (options.color === "auto" && tty.isatty(1));

  // The matcher recurses a few calls deep per character, which overflows Node's
  // default stack on long lines. A worker thread can have a much bigger one.
  const worker = new Worker(__filename, {
    workerData: { pattern, files, options: { ...options, highlight } },
    resourceLimits: { stackSizeMb: 256 },
  });
  worker.on("message", ({ chunks, exitCode }) => {
    for (const { fd, data } of chunks) writeAll(fd, data);
    process.exitCode = exitCode;
  });
  worker.on("error", (e) => {
    console.error(`grep: ${e.message}`);
    process.exitCode = 2;
  });
}

if (isMainThread) {
  main();
} else {
  const { pattern, files, options } = workerData;
  const grep = new Grep(new Regex(pattern), options);
  const exitCode = grep.run(files);
  parentPort.postMessage({ chunks: grep.chunks, exitCode });
}
