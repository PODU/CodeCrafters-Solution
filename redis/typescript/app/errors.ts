/** Thrown from inside a command. The message goes back to the client as an error reply. */
export class CommandError extends Error {
  static wrongType(): CommandError {
    return new CommandError("WRONGTYPE Operation against a key holding the wrong kind of value");
  }
}

export class ArityError extends Error {}

/** A number argument didn't parse. Becomes "value is not an integer or out of range". */
export class NumberFormatError extends Error {}

/** The bytes on the wire aren't valid RESP. The connection gets closed. */
export class ProtocolError extends Error {}
