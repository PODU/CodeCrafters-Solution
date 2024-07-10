/** literal holds the value of number and string tokens, and is null for everything else. */
record Token(TokenType type, String lexeme, Object literal, int line) { }
