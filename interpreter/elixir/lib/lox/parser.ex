defmodule Lox.Parser do
  @moduledoc """
  A recursive descent parser: one function per grammar rule, from lowest
  precedence (assignment) down to the tightest (primary). The tokens sit in a
  tuple and every rule takes the current position and returns `{node, position}`.

  A syntax error is reported, then thrown as `{:parse_error, position}` to
  unwind to the enclosing declaration, which skips ahead to the next statement
  (synchronize), so one mistake doesn't hide the others.
  """
  alias Lox.{Reporter, Token}
  alias Lox.Expr
  alias Lox.Stmt

  @max_arguments 255

  @doc "For the parse and evaluate commands, where the input is one expression. nil after an error."
  def parse_expression(tokens) do
    t = List.to_tuple(tokens)

    try do
      {expr, _position} = expression(t, 0)
      expr
    catch
      {:parse_error, _position} -> nil
    end
  end

  def parse_program(tokens), do: program(List.to_tuple(tokens), 0, [])

  defp program(t, p, acc) do
    if at_end?(t, p) do
      Enum.reverse(acc)
    else
      {stmt, p} = declaration(t, p)
      program(t, p, push(stmt, acc))
    end
  end

  defp push(nil, acc), do: acc
  defp push(stmt, acc), do: [stmt | acc]

  defp declaration(t, p) do
    try do
      cond do
        check(t, p, :CLASS) -> class_declaration(t, p + 1)
        check(t, p, :FUN) -> function(t, p + 1, "function")
        check(t, p, :VAR) -> var_declaration(t, p + 1)
        true -> statement(t, p)
      end
    catch
      {:parse_error, error_position} -> {nil, synchronize(t, error_position)}
    end
  end

  defp class_declaration(t, p) do
    {name, p} = consume(t, p, :IDENTIFIER, "Expect class name.")

    {superclass, p} =
      if check(t, p, :LESS) do
        {super_name, p} = consume(t, p + 1, :IDENTIFIER, "Expect superclass name.")
        {%Expr.Variable{id: make_ref(), name: super_name}, p}
      else
        {nil, p}
      end

    {_, p} = consume(t, p, :LEFT_BRACE, "Expect '{' before class body.")
    {methods, p} = methods(t, p, [])
    {_, p} = consume(t, p, :RIGHT_BRACE, "Expect '}' after class body.")
    {%Stmt.Class{name: name, superclass: superclass, methods: methods}, p}
  end

  defp methods(t, p, acc) do
    if check(t, p, :RIGHT_BRACE) or at_end?(t, p) do
      {Enum.reverse(acc), p}
    else
      {method, p} = function(t, p, "method")
      methods(t, p, [method | acc])
    end
  end

  defp function(t, p, kind) do
    {name, p} = consume(t, p, :IDENTIFIER, "Expect " <> kind <> " name.")
    {_, p} = consume(t, p, :LEFT_PAREN, "Expect '(' after " <> kind <> " name.")
    {params, p} = if check(t, p, :RIGHT_PAREN), do: {[], p}, else: parameters(t, p, [])
    {_, p} = consume(t, p, :RIGHT_PAREN, "Expect ')' after parameters.")
    {_, p} = consume(t, p, :LEFT_BRACE, "Expect '{' before " <> kind <> " body.")
    {body, p} = block(t, p, [])
    {%Stmt.Function{name: name, params: params, body: body}, p}
  end

  defp parameters(t, p, acc) do
    if length(acc) >= @max_arguments do
      Reporter.error(peek(t, p), "Can't have more than 255 parameters.")
    end

    {param, p} = consume(t, p, :IDENTIFIER, "Expect parameter name.")
    acc = [param | acc]

    if check(t, p, :COMMA), do: parameters(t, p + 1, acc), else: {Enum.reverse(acc), p}
  end

  defp var_declaration(t, p) do
    {name, p} = consume(t, p, :IDENTIFIER, "Expect variable name.")
    {initializer, p} = if check(t, p, :EQUAL), do: expression(t, p + 1), else: {nil, p}
    {_, p} = consume(t, p, :SEMICOLON, "Expect ';' after variable declaration.")
    {%Stmt.Var{name: name, initializer: initializer}, p}
  end

  defp statement(t, p) do
    case peek(t, p).type do
      :FOR ->
        for_statement(t, p + 1)

      :IF ->
        if_statement(t, p + 1)

      :PRINT ->
        {value, p} = expression(t, p + 1)
        {_, p} = consume(t, p, :SEMICOLON, "Expect ';' after value.")
        {%Stmt.Print{expression: value}, p}

      :RETURN ->
        return_statement(t, p + 1)

      :WHILE ->
        {_, p} = consume(t, p + 1, :LEFT_PAREN, "Expect '(' after 'while'.")
        {condition, p} = expression(t, p)
        {_, p} = consume(t, p, :RIGHT_PAREN, "Expect ')' after condition.")
        {body, p} = statement(t, p)
        {%Stmt.While{condition: condition, body: body}, p}

      :LEFT_BRACE ->
        {statements, p} = block(t, p + 1, [])
        {%Stmt.Block{statements: statements}, p}

      _ ->
        {expr, p} = expression(t, p)
        {_, p} = consume(t, p, :SEMICOLON, "Expect ';' after expression.")
        {%Stmt.Expression{expression: expr}, p}
    end
  end

  # There's no for loop at runtime. It becomes a while loop wrapped in a block.
  defp for_statement(t, p) do
    {_, p} = consume(t, p, :LEFT_PAREN, "Expect '(' after 'for'.")

    {initializer, p} =
      cond do
        check(t, p, :SEMICOLON) ->
          {nil, p + 1}

        check(t, p, :VAR) ->
          var_declaration(t, p + 1)

        true ->
          {expr, p} = expression(t, p)
          {_, p} = consume(t, p, :SEMICOLON, "Expect ';' after expression.")
          {%Stmt.Expression{expression: expr}, p}
      end

    {condition, p} =
      if check(t, p, :SEMICOLON), do: {%Expr.Literal{value: true}, p}, else: expression(t, p)

    {_, p} = consume(t, p, :SEMICOLON, "Expect ';' after loop condition.")
    {increment, p} = if check(t, p, :RIGHT_PAREN), do: {nil, p}, else: expression(t, p)
    {_, p} = consume(t, p, :RIGHT_PAREN, "Expect ')' after for clauses.")
    {body, p} = statement(t, p)

    body =
      if increment,
        do: %Stmt.Block{statements: [body, %Stmt.Expression{expression: increment}]},
        else: body

    loop = %Stmt.While{condition: condition, body: body}
    {if(initializer, do: %Stmt.Block{statements: [initializer, loop]}, else: loop), p}
  end

  defp if_statement(t, p) do
    {_, p} = consume(t, p, :LEFT_PAREN, "Expect '(' after 'if'.")
    {condition, p} = expression(t, p)
    {_, p} = consume(t, p, :RIGHT_PAREN, "Expect ')' after if condition.")
    {then_branch, p} = statement(t, p)
    # An else belongs to the nearest if, which is what grabbing it right here does.
    {else_branch, p} = if check(t, p, :ELSE), do: statement(t, p + 1), else: {nil, p}
    {%Stmt.If{condition: condition, then_branch: then_branch, else_branch: else_branch}, p}
  end

  defp return_statement(t, p) do
    keyword = elem(t, p - 1)
    {value, p} = if check(t, p, :SEMICOLON), do: {nil, p}, else: expression(t, p)
    {_, p} = consume(t, p, :SEMICOLON, "Expect ';' after return value.")
    {%Stmt.Return{keyword: keyword, value: value}, p}
  end

  # The opening brace has been consumed already.
  defp block(t, p, acc) do
    if check(t, p, :RIGHT_BRACE) or at_end?(t, p) do
      {_, p} = consume(t, p, :RIGHT_BRACE, "Expect '}' after block.")
      {Enum.reverse(acc), p}
    else
      {stmt, p} = declaration(t, p)
      block(t, p, push(stmt, acc))
    end
  end

  # Expressions, from loosest to tightest.

  defp expression(t, p), do: assignment(t, p)

  defp assignment(t, p) do
    {target, p} = logic_or(t, p)

    if check(t, p, :EQUAL) do
      equals = peek(t, p)
      # Right associative: a = b = c.
      {value, p} = assignment(t, p + 1)

      case target do
        %Expr.Variable{name: name} ->
          {%Expr.Assign{id: make_ref(), name: name, value: value}, p}

        %Expr.Get{object: object, name: name} ->
          {%Expr.Set{object: object, name: name, value: value}, p}

        _ ->
          # Reported, but not thrown: the parser is still in a sane state.
          Reporter.error(equals, "Invalid assignment target.")
          {target, p}
      end
    else
      {target, p}
    end
  end

  defp logic_or(t, p), do: left_assoc(t, p, [:OR], &logic_and/2, :logical)
  defp logic_and(t, p), do: left_assoc(t, p, [:AND], &equality/2, :logical)
  defp equality(t, p), do: left_assoc(t, p, [:BANG_EQUAL, :EQUAL_EQUAL], &comparison/2, :binary)

  defp comparison(t, p),
    do: left_assoc(t, p, [:GREATER, :GREATER_EQUAL, :LESS, :LESS_EQUAL], &term/2, :binary)

  defp term(t, p), do: left_assoc(t, p, [:MINUS, :PLUS], &factor/2, :binary)
  defp factor(t, p), do: left_assoc(t, p, [:SLASH, :STAR], &unary/2, :binary)

  # operand (op operand)*, folded to the left.
  defp left_assoc(t, p, operators, operand, kind) do
    {left, p} = operand.(t, p)
    left_assoc_rest(t, p, left, operators, operand, kind)
  end

  defp left_assoc_rest(t, p, left, operators, operand, kind) do
    operator = peek(t, p)

    if operator.type in operators do
      {right, p} = operand.(t, p + 1)

      node =
        case kind do
          :logical -> %Expr.Logical{left: left, operator: operator, right: right}
          :binary -> %Expr.Binary{left: left, operator: operator, right: right}
        end

      left_assoc_rest(t, p, node, operators, operand, kind)
    else
      {left, p}
    end
  end

  defp unary(t, p) do
    operator = peek(t, p)

    if operator.type in [:BANG, :MINUS] do
      {right, p} = unary(t, p + 1)
      {%Expr.Unary{operator: operator, right: right}, p}
    else
      call(t, p)
    end
  end

  defp call(t, p) do
    {expr, p} = primary(t, p)
    call_rest(t, p, expr)
  end

  defp call_rest(t, p, expr) do
    cond do
      check(t, p, :LEFT_PAREN) ->
        {call, p} = finish_call(t, p + 1, expr)
        call_rest(t, p, call)

      check(t, p, :DOT) ->
        {name, p} = consume(t, p + 1, :IDENTIFIER, "Expect property name after '.'.")
        call_rest(t, p, %Expr.Get{object: expr, name: name})

      true ->
        {expr, p}
    end
  end

  defp finish_call(t, p, callee) do
    {arguments, p} = if check(t, p, :RIGHT_PAREN), do: {[], p}, else: arguments(t, p, [])
    {paren, p} = consume(t, p, :RIGHT_PAREN, "Expect ')' after arguments.")
    {%Expr.Call{callee: callee, paren: paren, arguments: arguments}, p}
  end

  defp arguments(t, p, acc) do
    if length(acc) >= @max_arguments do
      Reporter.error(peek(t, p), "Can't have more than 255 arguments.")
    end

    {argument, p} = expression(t, p)
    acc = [argument | acc]

    if check(t, p, :COMMA), do: arguments(t, p + 1, acc), else: {Enum.reverse(acc), p}
  end

  defp primary(t, p) do
    token = peek(t, p)

    case token.type do
      :FALSE ->
        {%Expr.Literal{value: false}, p + 1}

      :TRUE ->
        {%Expr.Literal{value: true}, p + 1}

      :NIL ->
        {%Expr.Literal{value: nil}, p + 1}

      type when type in [:NUMBER, :STRING] ->
        {%Expr.Literal{value: token.literal}, p + 1}

      :SUPER ->
        {_, after_dot} = consume(t, p + 1, :DOT, "Expect '.' after 'super'.")
        {method, after_method} = consume(t, after_dot, :IDENTIFIER, "Expect superclass method name.")
        {%Expr.Super{id: make_ref(), keyword: token, method: method}, after_method}

      :THIS ->
        {%Expr.This{id: make_ref(), keyword: token}, p + 1}

      :IDENTIFIER ->
        {%Expr.Variable{id: make_ref(), name: token}, p + 1}

      :LEFT_PAREN ->
        {expr, after_expr} = expression(t, p + 1)
        {_, after_paren} = consume(t, after_expr, :RIGHT_PAREN, "Expect ')' after expression.")
        {%Expr.Grouping{expression: expr}, after_paren}

      _ ->
        fail(t, p, "Expect expression.")
    end
  end

  defp peek(t, p), do: elem(t, p)

  defp at_end?(t, p), do: elem(t, p).type == :EOF

  # The EOF token never matches, as in the reference.
  defp check(t, p, type), do: elem(t, p).type == type

  defp consume(t, p, type, message) do
    if check(t, p, type), do: {elem(t, p), p + 1}, else: fail(t, p, message)
  end

  defp fail(t, p, message) do
    %Token{} = token = peek(t, p)
    Reporter.error(token, message)
    throw({:parse_error, p})
  end

  # Skips tokens until we're probably at the start of a fresh statement.
  defp synchronize(t, p) do
    p = if at_end?(t, p), do: p, else: p + 1
    synchronize_loop(t, p)
  end

  defp synchronize_loop(t, p) do
    cond do
      at_end?(t, p) -> p
      elem(t, p - 1).type == :SEMICOLON -> p
      peek(t, p).type in [:CLASS, :FUN, :VAR, :FOR, :IF, :WHILE, :PRINT, :RETURN] -> p
      true -> synchronize_loop(t, p + 1)
    end
  end
end
