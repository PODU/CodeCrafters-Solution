import type { Token } from "./token.ts";

/** An error while the program runs. The token gives us the line number for the report. */
export class RuntimeError extends Error {
  readonly token: Token;

  constructor(token: Token, message: string) {
    super(message);
    this.token = token;
  }
}
