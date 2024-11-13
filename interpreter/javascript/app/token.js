/** A scanned token. literal holds the value of NUMBER and STRING tokens, null otherwise. */
export class Token {
  constructor(type, lexeme, literal, line) {
    this.type = type;
    this.lexeme = lexeme;
    this.literal = literal;
    this.line = line;
  }
}

export const KEYWORDS = new Map([
  ["and", "AND"], ["class", "CLASS"], ["else", "ELSE"], ["false", "FALSE"],
  ["for", "FOR"], ["fun", "FUN"], ["if", "IF"], ["nil", "NIL"],
  ["or", "OR"], ["print", "PRINT"], ["return", "RETURN"], ["super", "SUPER"],
  ["this", "THIS"], ["true", "TRUE"], ["var", "VAR"], ["while", "WHILE"],
]);
