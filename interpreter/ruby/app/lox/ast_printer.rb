# frozen_string_literal: true

module Lox
  # Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command.
  module AstPrinter
    module_function

    def print(expr)
      case expr
      when Ast::Binary, Ast::Logical then wrap(expr.operator.lexeme, expr.left, expr.right)
      when Ast::Grouping then wrap("group", expr.expression)
      when Ast::Unary then wrap(expr.operator.lexeme, expr.right)
      when Ast::Literal then literal(expr.value)
      when Ast::Variable then expr.name.lexeme
      when Ast::Assign then wrap("= #{expr.name.lexeme}", expr.value)
      when Ast::Call then "(call #{print(expr.callee)}#{expr.arguments.map { |a| " #{print(a)}" }.join})"
      when Ast::Get then "(. #{print(expr.object)} #{expr.name.lexeme})"
      when Ast::Set then "(= #{print(expr.object)} #{expr.name.lexeme} #{print(expr.value)})"
      when Ast::This then "this"
      when Ast::Super then "(super #{expr.method.lexeme})"
      else raise ArgumentError, "unexpected node #{expr.inspect}"
      end
    end

    def literal(value)
      case value
      when nil then "nil"
      when Float then Numbers.literal(value)
      else value.to_s # true, false and strings print as themselves
      end
    end

    def wrap(name, *parts)
      "(#{name}#{parts.map { |part| " #{print(part)}" }.join})"
    end
  end
end
