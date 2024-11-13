import { eprintln } from "./output.js";

/** Prints compile and runtime errors in the format the tests expect, and remembers whether there were any. */
export class Reporter {
  constructor() {
    this.hadError = false;
  }

  error(line, message) {
    this.report(line, "", message);
  }

  errorAt(token, message) {
    if (token.type === "EOF") {
      this.report(token.line, " at end", message);
    } else {
      this.report(token.line, ` at '${token.lexeme}'`, message);
    }
  }

  runtimeError(error) {
    eprintln(`${error.message}\n[line ${error.token.line}]`);
  }

  report(line, where, message) {
    eprintln(`[line ${line}] Error${where}: ${message}`);
    this.hadError = true;
  }
}
