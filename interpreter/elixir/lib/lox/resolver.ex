defmodule Lox.Resolver do
  @moduledoc """
  Runs once over the program before it executes. It works out, for every
  variable use, how many scopes out its declaration lives, so a closure keeps
  seeing the variable it closed over even if a same-named one appears later.
  It also catches mistakes like returning from top-level code.

  The depth of each resolved node is stored in the process dictionary under
  `{:lox_depth, node_id}`; a node with no entry is a global. The resolver's
  own state (a stack of scopes, each mapping a name to whether its initializer
  has finished, plus the kind of function and class we're in) is threaded
  through as a map.
  """
  alias Lox.Reporter
  alias Lox.Expr
  alias Lox.Stmt

  def resolve(program) do
    resolve_statements(program, %{scopes: [], function: :none, class: :none})
    :ok
  end

  defp resolve_statements(statements, state), do: Enum.reduce(statements, state, &resolve_stmt/2)

  # Each clause returns the new state.

  defp resolve_stmt(%Stmt.Block{statements: statements}, state) do
    state = resolve_statements(statements, begin_scope(state))
    end_scope(state)
  end

  defp resolve_stmt(%Stmt.Var{name: name, initializer: initializer}, state) do
    state = declare(state, name)
    if initializer, do: resolve_expr(initializer, state)
    define(state, name)
  end

  defp resolve_stmt(%Stmt.Function{name: name} = function, state) do
    # Defined before the body is resolved, so a function can call itself.
    state = state |> declare(name) |> define(name)
    resolve_function(function, :function, state)
  end

  defp resolve_stmt(%Stmt.Class{} = class, state), do: resolve_class(class, state)

  defp resolve_stmt(%Stmt.Expression{expression: expr}, state) do
    resolve_expr(expr, state)
    state
  end

  defp resolve_stmt(%Stmt.If{condition: condition, then_branch: then_branch, else_branch: else_branch}, state) do
    resolve_expr(condition, state)
    state = resolve_stmt(then_branch, state)
    if else_branch, do: resolve_stmt(else_branch, state), else: state
  end

  defp resolve_stmt(%Stmt.Print{expression: expr}, state) do
    resolve_expr(expr, state)
    state
  end

  defp resolve_stmt(%Stmt.Return{keyword: keyword, value: value}, state) do
    if state.function == :none do
      Reporter.error(keyword, "Can't return from top-level code.")
    end

    if value do
      if state.function == :initializer do
        Reporter.error(keyword, "Can't return a value from an initializer.")
      end

      resolve_expr(value, state)
    end

    state
  end

  defp resolve_stmt(%Stmt.While{condition: condition, body: body}, state) do
    resolve_expr(condition, state)
    resolve_stmt(body, state)
  end

  defp resolve_class(%Stmt.Class{name: name, superclass: superclass, methods: methods}, state) do
    enclosing_class = state.class
    state = %{state | class: :class} |> declare(name) |> define(name)

    state =
      if superclass do
        if name.lexeme == superclass.name.lexeme do
          Reporter.error(superclass.name, "A class can't inherit from itself.")
        end

        state = %{state | class: :subclass}
        resolve_expr(superclass, state)
        # Methods of a subclass sit inside an extra scope that holds "super".
        state |> begin_scope() |> put_in_scope("super")
      else
        state
      end

    state = state |> begin_scope() |> put_in_scope("this")

    state =
      Enum.reduce(methods, state, fn method, acc ->
        kind = if method.name.lexeme == "init", do: :initializer, else: :method
        resolve_function(method, kind, acc)
      end)

    state = end_scope(state)
    state = if superclass, do: end_scope(state), else: state
    %{state | class: enclosing_class}
  end

  defp resolve_function(%Stmt.Function{params: params, body: body}, kind, state) do
    enclosing_function = state.function
    state = begin_scope(%{state | function: kind})
    state = Enum.reduce(params, state, fn param, acc -> acc |> declare(param) |> define(param) end)
    state = resolve_statements(body, state)
    state = end_scope(state)
    %{state | function: enclosing_function}
  end

  # Scopes don't change inside an expression.

  defp resolve_expr(%Expr.Variable{id: id, name: name}, state) do
    case state.scopes do
      [scope | _] ->
        if Map.get(scope, name.lexeme) == false do
          Reporter.error(name, "Can't read local variable in its own initializer.")
        end

      [] ->
        :ok
    end

    resolve_local(id, name, state)
  end

  defp resolve_expr(%Expr.Assign{id: id, name: name, value: value}, state) do
    resolve_expr(value, state)
    resolve_local(id, name, state)
  end

  defp resolve_expr(%Expr.Binary{left: left, right: right}, state) do
    resolve_expr(left, state)
    resolve_expr(right, state)
  end

  defp resolve_expr(%Expr.Logical{left: left, right: right}, state) do
    resolve_expr(left, state)
    resolve_expr(right, state)
  end

  defp resolve_expr(%Expr.Call{callee: callee, arguments: arguments}, state) do
    resolve_expr(callee, state)
    Enum.each(arguments, &resolve_expr(&1, state))
  end

  defp resolve_expr(%Expr.Get{object: object}, state), do: resolve_expr(object, state)

  defp resolve_expr(%Expr.Set{object: object, value: value}, state) do
    resolve_expr(value, state)
    resolve_expr(object, state)
  end

  defp resolve_expr(%Expr.Grouping{expression: expr}, state), do: resolve_expr(expr, state)
  defp resolve_expr(%Expr.Unary{right: right}, state), do: resolve_expr(right, state)
  defp resolve_expr(%Expr.Literal{}, _state), do: :ok

  defp resolve_expr(%Expr.This{id: id, keyword: keyword}, state) do
    if state.class == :none do
      Reporter.error(keyword, "Can't use 'this' outside of a class.")
    else
      resolve_local(id, keyword, state)
    end
  end

  defp resolve_expr(%Expr.Super{id: id, keyword: keyword}, state) do
    cond do
      state.class == :none ->
        Reporter.error(keyword, "Can't use 'super' outside of a class.")

      state.class != :subclass ->
        Reporter.error(keyword, "Can't use 'super' in a class with no superclass.")

      true ->
        resolve_local(id, keyword, state)
    end
  end

  # Records how many scopes out the name lives. Nothing found means it's a global.
  defp resolve_local(id, name, state) do
    found =
      state.scopes
      |> Enum.with_index()
      |> Enum.find(fn {scope, _depth} -> Map.has_key?(scope, name.lexeme) end)

    case found do
      {_scope, depth} -> Process.put({:lox_depth, id}, depth)
      nil -> :ok
    end

    :ok
  end

  # Scopes are kept innermost first.

  defp begin_scope(state), do: %{state | scopes: [%{} | state.scopes]}

  defp end_scope(%{scopes: [_ | rest]} = state), do: %{state | scopes: rest}

  defp put_in_scope(%{scopes: [scope | rest]} = state, name),
    do: %{state | scopes: [Map.put(scope, name, true) | rest]}

  # Declared but not ready yet, so its own initializer can't read it. Globals aren't tracked.
  defp declare(%{scopes: []} = state, _name), do: state

  defp declare(%{scopes: [scope | rest]} = state, name) do
    if Map.has_key?(scope, name.lexeme) do
      Reporter.error(name, "Already a variable with this name in this scope.")
    end

    %{state | scopes: [Map.put(scope, name.lexeme, false) | rest]}
  end

  defp define(%{scopes: []} = state, _name), do: state

  defp define(%{scopes: [scope | rest]} = state, name),
    do: %{state | scopes: [Map.put(scope, name.lexeme, true) | rest]}
end
