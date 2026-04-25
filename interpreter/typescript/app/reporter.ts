import type { Token } from "./token.ts";
import type { RuntimeError } from "./runtimeError.ts";
import { eprintln } from "./output.ts";

/** Prints compile and runtime errors in the format the tests expect, and remembers whether there were any. */
export class Reporter {
  hadError = false;

  errorAtLine(line: number, message: string): void {
    this.report(line, "", message);
  }

  errorAt(token: Token, message: string): void {
    if (token.type === "EOF") {
      this.report(token.line, " at end", message);
    } else {
      this.report(token.line, " at '" + token.lexeme + "'", message);
    }
  }

  runtimeError(error: RuntimeError): void {
    eprintln(error.message + "\n[line " + error.token.line + "]");
  }

  private report(line: number, where: string, message: string): void {
    eprintln("[line " + line + "] Error" + where + ": " + message);
    this.hadError = true;
  }
}
