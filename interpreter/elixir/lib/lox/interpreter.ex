defmodule Lox.Interpreter do
  @moduledoc """
  Walks the syntax tree and runs it. The current environment is passed
  explicitly to every function. Lox values are: nil, true/false, numbers
  (floats or :inf/:neg_inf/:nan, see Lox.Numbers), strings (binaries),
  LoxFunction, LoxClass, LoxInstance and the native clock, `{:native, :clock}`.

  A return statement unwinds as a throw of `{:lox_return, value}`; runtime
  errors are thrown by `Lox.Runtime.error/2`.
  """
  alias Lox.{Environment, LoxClass, LoxFunction, LoxInstance, Numbers, Output, Runtime}
  alias Lox.Expr
  alias Lox.Stmt
  import Lox.Numbers, only: [is_lox_number: 1]

  @doc "The global environment, with clock() in it."
  def new_globals do
    globals = Environment.new(nil)
    Environment.define(globals, "clock", {:native, :clock})
    Process.put(:lox_globals, globals)
    globals
  end

  defp globals, do: Process.get(:lox_globals)

  def execute_program(statements, env), do: Enum.each(statements, &execute(&1, env))

  defp execute(%Stmt.Expression{expression: expr}, env) do
    evaluate(expr, env)
    :ok
  end

  defp execute(%Stmt.Print{expression: expr}, env), do: Output.print(stringify(evaluate(expr, env)))

  defp execute(%Stmt.Var{name: name, initializer: initializer}, env) do
    value = if initializer, do: evaluate(initializer, env), else: nil
    Environment.define(env, name.lexeme, value)
  end

  defp execute(%Stmt.Block{statements: statements}, env),
    do: execute_block(statements, Environment.new(env))

  defp execute(%Stmt.If{condition: condition, then_branch: then_branch, else_branch: else_branch}, env) do
    cond do
      truthy?(evaluate(condition, env)) -> execute(then_branch, env)
      else_branch != nil -> execute(else_branch, env)
      true -> :ok
    end
  end

  defp execute(%Stmt.While{condition: condition, body: body} = loop, env) do
    if truthy?(evaluate(condition, env)) do
      execute(body, env)
      execute(loop, env)
    else
      :ok
    end
  end

  defp execute(%Stmt.Function{name: name} = declaration, env),
    do: Environment.define(env, name.lexeme, make_function(declaration, env, false))

  defp execute(%Stmt.Return{value: value}, env) do
    result = if value, do: evaluate(value, env), else: nil
    throw({:lox_return, result})
  end

  defp execute(%Stmt.Class{} = class, env), do: define_class(class, env)

  defp execute_block(statements, env), do: Enum.each(statements, &execute(&1, env))

  defp define_class(%Stmt.Class{name: name, superclass: superclass_expr, methods: methods}, env) do
    superclass =
      if superclass_expr do
        case evaluate(superclass_expr, env) do
          %LoxClass{} = class -> class
          _ -> Runtime.error(superclass_expr.name, "Superclass must be a class.")
        end
      end

    Environment.define(env, name.lexeme, nil)

    # Matches the extra scope the resolver made, so "super" sits where it expects.
    method_env =
      if superclass do
        scope = Environment.new(env)
        Environment.define(scope, "super", superclass)
        scope
      else
        env
      end

    method_map =
      Map.new(methods, fn method ->
        {method.name.lexeme, make_function(method, method_env, method.name.lexeme == "init")}
      end)

    class = %LoxClass{id: make_ref(), name: name.lexeme, superclass: superclass, methods: method_map}
    Environment.assign(env, name, class)
  end

  def evaluate(%Expr.Literal{value: value}, _env), do: value
  def evaluate(%Expr.Grouping{expression: expr}, env), do: evaluate(expr, env)

  def evaluate(%Expr.Unary{operator: operator, right: right}, env) do
    value = evaluate(right, env)

    case operator.type do
      :BANG ->
        not truthy?(value)

      :MINUS ->
        if is_lox_number(value),
          do: Numbers.neg(value),
          else: Runtime.error(operator, "Operand must be a number.")
    end
  end

  def evaluate(%Expr.Binary{left: left, operator: operator, right: right}, env) do
    a = evaluate(left, env)
    b = evaluate(right, env)
    binary(operator, a, b)
  end

  # Short-circuits, and hands back the operand itself rather than true or false.
  def evaluate(%Expr.Logical{left: left, operator: operator, right: right}, env) do
    value = evaluate(left, env)
    if (operator.type == :OR) == truthy?(value), do: value, else: evaluate(right, env)
  end

  def evaluate(%Expr.Variable{id: id, name: name}, env), do: look_up(id, name, env)

  def evaluate(%Expr.Assign{id: id, name: name, value: value_expr}, env) do
    value = evaluate(value_expr, env)

    case Process.get({:lox_depth, id}) do
      nil -> Environment.assign(globals(), name, value)
      depth -> Environment.assign_at(env, depth, name.lexeme, value)
    end

    value
  end

  def evaluate(%Expr.Call{callee: callee_expr, paren: paren, arguments: argument_exprs}, env) do
    callee = evaluate(callee_expr, env)
    arguments = Enum.map(argument_exprs, &evaluate(&1, env))

    case arity(callee) do
      nil ->
        Runtime.error(paren, "Can only call functions and classes.")

      arity when arity != length(arguments) ->
        Runtime.error(
          paren,
          "Expected #{arity} arguments but got #{length(arguments)}."
        )

      _ ->
        call(callee, arguments)
    end
  end

  def evaluate(%Expr.Get{object: object_expr, name: name}, env) do
    case evaluate(object_expr, env) do
      %LoxInstance{} = instance -> instance_get(instance, name)
      _ -> Runtime.error(name, "Only instances have properties.")
    end
  end

  def evaluate(%Expr.Set{object: object_expr, name: name, value: value_expr}, env) do
    case evaluate(object_expr, env) do
      %LoxInstance{ref: ref} ->
        value = evaluate(value_expr, env)
        Process.put({:lox_fields, ref}, Map.put(fields(ref), name.lexeme, value))
        value

      _ ->
        Runtime.error(name, "Only instances have fields.")
    end
  end

  def evaluate(%Expr.This{id: id, keyword: keyword}, env), do: look_up(id, keyword, env)

  def evaluate(%Expr.Super{id: id, method: method}, env) do
    depth = Process.get({:lox_depth, id})
    superclass = Environment.get_at(env, depth, "super")
    # "this" always lives one scope inside the scope that holds "super".
    instance = Environment.get_at(env, depth - 1, "this")

    case find_method(superclass, method.lexeme) do
      nil -> Runtime.error(method, "Undefined property '" <> method.lexeme <> "'.")
      function -> bind(function, instance)
    end
  end

  defp binary(%{type: :PLUS}, a, b) when is_lox_number(a) and is_lox_number(b), do: Numbers.add(a, b)
  defp binary(%{type: :PLUS}, a, b) when is_binary(a) and is_binary(b), do: a <> b

  defp binary(%{type: :PLUS} = operator, _a, _b),
    do: Runtime.error(operator, "Operands must be two numbers or two strings.")

  defp binary(%{type: :EQUAL_EQUAL}, a, b), do: equal?(a, b)
  defp binary(%{type: :BANG_EQUAL}, a, b), do: not equal?(a, b)

  defp binary(operator, a, b) when is_lox_number(a) and is_lox_number(b) do
    case operator.type do
      :MINUS -> Numbers.sub(a, b)
      :STAR -> Numbers.mul(a, b)
      # Dividing by zero gives an infinity or NaN, as with any double.
      :SLASH -> Numbers.divide(a, b)
      :GREATER -> Numbers.compare(:gt, a, b)
      :GREATER_EQUAL -> Numbers.compare(:ge, a, b)
      :LESS -> Numbers.compare(:lt, a, b)
      :LESS_EQUAL -> Numbers.compare(:le, a, b)
    end
  end

  defp binary(operator, _a, _b), do: Runtime.error(operator, "Operands must be numbers.")

  defp look_up(id, name, env) do
    case Process.get({:lox_depth, id}) do
      nil -> Environment.get(globals(), name)
      depth -> Environment.get_at(env, depth, name.lexeme)
    end
  end

  defp make_function(declaration, closure, initializer?) do
    %LoxFunction{id: make_ref(), declaration: declaration, closure: closure, is_initializer: initializer?}
  end

  defp arity({:native, :clock}), do: 0
  defp arity(%LoxFunction{declaration: declaration}), do: length(declaration.params)

  # A class takes the arguments of its init, found through the superclass chain.
  defp arity(%LoxClass{} = class) do
    case find_method(class, "init") do
      nil -> 0
      initializer -> arity(initializer)
    end
  end

  defp arity(_not_callable), do: nil

  defp call({:native, :clock}, []), do: :os.system_time(:millisecond) / 1000

  # Calling a class makes an instance and runs init, if there is one, with the arguments.
  defp call(%LoxClass{} = class, arguments) do
    instance = %LoxInstance{ref: make_ref(), class: class}

    case find_method(class, "init") do
      nil -> :ok
      initializer -> call(bind(initializer, instance), arguments)
    end

    instance
  end

  defp call(%LoxFunction{declaration: declaration, closure: closure, is_initializer: initializer?}, arguments) do
    env = Environment.new(closure)

    declaration.params
    |> Enum.zip(arguments)
    |> Enum.each(fn {param, argument} -> Environment.define(env, param.lexeme, argument) end)

    # init always hands back the instance, even after a bare "return;".
    try do
      execute_block(declaration.body, env)
      if initializer?, do: Environment.get_at(closure, 0, "this"), else: nil
    catch
      {:lox_return, value} ->
        if initializer?, do: Environment.get_at(closure, 0, "this"), else: value
    end
  end

  # A copy of the method with "this" pointing at the given instance.
  defp bind(%LoxFunction{closure: closure} = function, instance) do
    env = Environment.new(closure)
    Environment.define(env, "this", instance)
    %LoxFunction{function | id: make_ref(), closure: env}
  end

  defp find_method(nil, _name), do: nil

  defp find_method(%LoxClass{methods: methods, superclass: superclass}, name) do
    case Map.fetch(methods, name) do
      {:ok, method} -> method
      :error -> find_method(superclass, name)
    end
  end

  defp fields(ref), do: Process.get({:lox_fields, ref}, %{})

  # Fields win over methods, so a field can shadow a method of the same name.
  defp instance_get(%LoxInstance{ref: ref, class: class} = instance, name) do
    case Map.fetch(fields(ref), name.lexeme) do
      {:ok, value} ->
        value

      :error ->
        case find_method(class, name.lexeme) do
          nil -> Runtime.error(name, "Undefined property '" <> name.lexeme <> "'.")
          method -> bind(method, instance)
        end
    end
  end

  # Only false and nil are falsey. Everything else, including 0 and "", is true.
  defp truthy?(nil), do: false
  defp truthy?(false), do: false
  defp truthy?(_), do: true

  defp equal?(a, b) when is_lox_number(a) and is_lox_number(b), do: Numbers.equal?(a, b)
  defp equal?(%LoxFunction{id: x}, %LoxFunction{id: y}), do: x == y
  defp equal?(%LoxClass{id: x}, %LoxClass{id: y}), do: x == y
  defp equal?(%LoxInstance{ref: x}, %LoxInstance{ref: y}), do: x == y
  defp equal?(a, b), do: a === b

  def stringify(nil), do: "nil"
  def stringify(true), do: "true"
  def stringify(false), do: "false"
  def stringify(value) when is_lox_number(value), do: Numbers.plain(value)
  def stringify(value) when is_binary(value), do: value
  def stringify(%LoxFunction{declaration: declaration}), do: "<fn " <> declaration.name.lexeme <> ">"
  def stringify({:native, _name}), do: "<native fn>"
  def stringify(%LoxClass{name: name}), do: name
  def stringify(%LoxInstance{class: class}), do: class.name <> " instance"
end
