# frozen_string_literal: true

module Lox
  # literal holds the value of NUMBER (Float) and STRING (String) tokens, and is nil otherwise.
  Token = Struct.new(:type, :lexeme, :literal, :line)

  # Token types are symbols, printed upper-case by tokenize: :left_paren is LEFT_PAREN.
  KEYWORDS = %w[and class else false for fun if nil or print return super this true var while]
             .to_h { |word| [word, word.to_sym] }.freeze
end
