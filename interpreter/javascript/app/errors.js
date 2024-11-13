/** An error while the program runs. The token gives the line number for the report. */
export class RuntimeError {
  constructor(token, message) {
    this.token = token;
    this.message = message;
  }
}

/** Unwinds out of a function body when a return statement runs. */
export class ReturnSignal {
  constructor(value) {
    this.value = value;
  }
}
