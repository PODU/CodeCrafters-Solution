defmodule Lox.AstPrinter do
  @moduledoc "Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command."
  alias Lox.{Expr, Numbers}
  import Lox.Numbers, only: [is_lox_number: 1]

  def print(%Expr.Binary{left: left, operator: op, right: right}), do: wrap(op.lexeme, [left, right])
  def print(%Expr.Logical{left: left, operator: op, right: right}), do: wrap(op.lexeme, [left, right])
  def print(%Expr.Grouping{expression: expr}), do: wrap("group", [expr])
  def print(%Expr.Unary{operator: op, right: right}), do: wrap(op.lexeme, [right])
  def print(%Expr.Literal{value: nil}), do: "nil"
  def print(%Expr.Literal{value: true}), do: "true"
  def print(%Expr.Literal{value: false}), do: "false"
  def print(%Expr.Literal{value: value}) when is_lox_number(value), do: Numbers.literal(value)
  def print(%Expr.Literal{value: value}) when is_binary(value), do: value
  def print(%Expr.Variable{name: name}), do: name.lexeme
  def print(%Expr.Assign{name: name, value: value}), do: wrap("= " <> name.lexeme, [value])

  def print(%Expr.Call{callee: callee, arguments: arguments}),
    do: "(call " <> print(callee) <> parts(arguments) <> ")"

  def print(%Expr.Get{object: object, name: name}),
    do: "(. " <> print(object) <> " " <> name.lexeme <> ")"

  def print(%Expr.Set{object: object, name: name, value: value}),
    do: "(= " <> print(object) <> " " <> name.lexeme <> " " <> print(value) <> ")"

  def print(%Expr.This{}), do: "this"
  def print(%Expr.Super{method: method}), do: "(super " <> method.lexeme <> ")"

  defp wrap(name, exprs), do: "(" <> name <> parts(exprs) <> ")"

  defp parts(exprs), do: Enum.map_join(exprs, "", fn expr -> " " <> print(expr) end)
end
