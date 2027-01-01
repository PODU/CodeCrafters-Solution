defmodule Lox.Runtime do
  @moduledoc """
  Runtime errors unwind as a throw of `{:lox_runtime_error, line, message}`,
  which the command line catches and reports.
  """

  def error(token, message), do: throw({:lox_runtime_error, token.line, message})
end

defmodule Lox.LoxFunction do
  @moduledoc """
  A user function or method. `id` gives it identity, so two functions are
  equal only if they're the same value (binding a method makes a new one).
  `closure` is an environment reference.
  """
  defstruct [:id, :declaration, :closure, is_initializer: false]
end

defmodule Lox.LoxClass do
  @moduledoc "A class. `methods` maps names to LoxFunctions; `superclass` is a LoxClass or nil."
  defstruct [:id, :name, :superclass, :methods]
end

defmodule Lox.LoxInstance do
  @moduledoc """
  An instance. Its fields are mutable, so they live in the process dictionary
  under `{:lox_fields, ref}`; `ref` is also its identity.
  """
  defstruct [:ref, :class]
end
