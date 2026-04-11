import { Grep, type Options } from "./grep.ts";
import { PatternError, Regex } from "./regex.ts";

const USAGE = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]";

function fail(message?: string): never {
  if (message) console.error(`grep: ${message}`);
  console.error(USAGE);
  process.exit(2);
}

function parseArgs(args: string[]): { pattern: string; files: string[]; options: Options } {
  const options: Options = { onlyMatching: false, recursive: false, color: "never" };
  let pattern: string | null = null;
  const files: string[] = [];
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
      if (when !== "always" && when !== "never" && when !== "auto") {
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

const { pattern, files, options } = parseArgs(process.argv.slice(2));

let regex: Regex;
try {
  regex = new Regex(pattern);
} catch (e) {
  if (!(e instanceof PatternError)) throw e;
  console.error(`grep: ${e.message}`);
  process.exit(2);
}

process.exitCode = new Grep(regex, options).run(files);
