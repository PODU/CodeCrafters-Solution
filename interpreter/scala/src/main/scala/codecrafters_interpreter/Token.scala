package codecrafters_interpreter

enum TokenType:
  case LEFT_PAREN, RIGHT_PAREN, LEFT_BRACE, RIGHT_BRACE,
    COMMA, DOT, MINUS, PLUS, SEMICOLON, SLASH, STAR

  // Operators that might be one or two characters
  case BANG, BANG_EQUAL,
    EQUAL, EQUAL_EQUAL,
    GREATER, GREATER_EQUAL,
    LESS, LESS_EQUAL

  case IDENTIFIER, STRING, NUMBER

  case AND, CLASS, ELSE, FALSE, FUN, FOR, IF, NIL, OR,
    PRINT, RETURN, SUPER, THIS, TRUE, VAR, WHILE

  case EOF

// literal is a Double for numbers, the String for strings, null otherwise.
final case class Token(tpe: TokenType, lexeme: String, literal: Any, line: Int)
