export type TokenType =
  // Punctuation
  | "LEFT_PAREN" | "RIGHT_PAREN" | "LEFT_BRACE" | "RIGHT_BRACE"
  | "COMMA" | "DOT" | "MINUS" | "PLUS" | "SEMICOLON" | "SLASH" | "STAR"
  // Operators that might be one or two characters
  | "BANG" | "BANG_EQUAL" | "EQUAL" | "EQUAL_EQUAL"
  | "GREATER" | "GREATER_EQUAL" | "LESS" | "LESS_EQUAL"
  // Literals
  | "IDENTIFIER" | "STRING" | "NUMBER"
  // Keywords
  | "AND" | "CLASS" | "ELSE" | "FALSE" | "FUN" | "FOR" | "IF" | "NIL" | "OR"
  | "PRINT" | "RETURN" | "SUPER" | "THIS" | "TRUE" | "VAR" | "WHILE"
  | "EOF";

/** literal holds the value of number and string tokens, and is null for everything else. */
export interface Token {
  readonly type: TokenType;
  readonly lexeme: string;
  readonly literal: number | string | null;
  readonly line: number;
}
