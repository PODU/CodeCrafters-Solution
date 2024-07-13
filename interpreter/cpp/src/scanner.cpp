#include "scanner.hpp"
#include <map>
#include "numbers.hpp"

namespace {

const std::map<std::string, TokenType>& keywords() {
    static const std::map<std::string, TokenType> KEYWORDS = {
        {"and", AND}, {"class", CLASS}, {"else", ELSE}, {"false", FALSE},
        {"for", FOR}, {"fun", FUN}, {"if", IF}, {"nil", NIL},
        {"or", OR}, {"print", PRINT}, {"return", RETURN}, {"super", SUPER},
        {"this", THIS}, {"true", TRUE}, {"var", VAR}, {"while", WHILE}};
    return KEYWORDS;
}

bool isDigit(char c) { return c >= '0' && c <= '9'; }

bool isAlpha(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'; }

} // namespace

std::vector<Token> Scanner::scanTokens() {
    while (!isAtEnd()) {
        start_ = current_;
        scanToken();
    }
    tokens_.push_back(Token(END_OF_FILE, "", Value(), line_));
    return tokens_;
}

void Scanner::scanToken() {
    char c = advance();
    switch (c) {
        case '(': add(LEFT_PAREN); break;
        case ')': add(RIGHT_PAREN); break;
        case '{': add(LEFT_BRACE); break;
        case '}': add(RIGHT_BRACE); break;
        case ',': add(COMMA); break;
        case '.': add(DOT); break;
        case '-': add(MINUS); break;
        case '+': add(PLUS); break;
        case ';': add(SEMICOLON); break;
        case '*': add(STAR); break;
        case '!': add(match('=') ? BANG_EQUAL : BANG); break;
        case '=': add(match('=') ? EQUAL_EQUAL : EQUAL); break;
        case '<': add(match('=') ? LESS_EQUAL : LESS); break;
        case '>': add(match('=') ? GREATER_EQUAL : GREATER); break;
        case '/':
            if (match('/')) {
                while (peek() != '\n' && !isAtEnd()) advance(); // a comment runs to the end of the line
            } else {
                add(SLASH);
            }
            break;
        case ' ': case '\r': case '\t': break;
        case '\n': line_++; break;
        case '"': string(); break;
        default:
            if (isDigit(c)) {
                number();
            } else if (isAlpha(c)) {
                identifier();
            } else {
                // Report a multi-byte UTF-8 character as one character.
                if (static_cast<unsigned char>(c) >= 0xC0) {
                    while (!isAtEnd() && (static_cast<unsigned char>(peek()) & 0xC0) == 0x80) advance();
                }
                reporter_.error(line_, "Unexpected character: " + source_.substr(start_, current_ - start_));
            }
    }
}

void Scanner::string() {
    while (peek() != '"' && !isAtEnd()) {
        if (peek() == '\n') line_++; // strings may span lines
        advance();
    }
    if (isAtEnd()) {
        reporter_.error(line_, "Unterminated string.");
        return;
    }
    advance(); // the closing quote
    add(STRING, Value::string(source_.substr(start_ + 1, current_ - start_ - 2)));
}

void Scanner::number() {
    while (isDigit(peek())) advance();
    // A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
    if (peek() == '.' && isDigit(peekNext())) {
        advance();
        while (isDigit(peek())) advance();
    }
    add(NUMBER, Value::number(numbers::parse(source_.substr(start_, current_ - start_))));
}

void Scanner::identifier() {
    while (isAlpha(peek()) || isDigit(peek())) advance();
    std::map<std::string, TokenType>::const_iterator found = keywords().find(source_.substr(start_, current_ - start_));
    add(found == keywords().end() ? IDENTIFIER : found->second);
}

bool Scanner::match(char expected) {
    if (isAtEnd() || source_[current_] != expected) return false;
    current_++;
    return true;
}

char Scanner::peek() const {
    return isAtEnd() ? '\0' : source_[current_];
}

char Scanner::peekNext() const {
    return current_ + 1 >= source_.size() ? '\0' : source_[current_ + 1];
}

void Scanner::add(TokenType type, const Value& literal) {
    tokens_.push_back(Token(type, source_.substr(start_, current_ - start_), literal, line_));
}
