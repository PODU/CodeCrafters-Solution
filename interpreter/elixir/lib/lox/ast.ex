# Syntax tree nodes. The nodes the resolver annotates (Variable, Assign, This,
# Super) carry a unique `id` (a reference made by the parser), and the depth the
# resolver works out is stored under that id. Two textually identical nodes get
# different ids, so they're never confused.

defmodule Lox.Expr.Assign do
  @moduledoc false
  defstruct [:id, :name, :value]
end

defmodule Lox.Expr.Binary do
  @moduledoc false
  defstruct [:left, :operator, :right]
end

defmodule Lox.Expr.Call do
  @moduledoc false
  defstruct [:callee, :paren, :arguments]
end

defmodule Lox.Expr.Get do
  @moduledoc false
  defstruct [:object, :name]
end

defmodule Lox.Expr.Grouping do
  @moduledoc false
  defstruct [:expression]
end

defmodule Lox.Expr.Literal do
  @moduledoc false
  defstruct [:value]
end

defmodule Lox.Expr.Logical do
  @moduledoc false
  defstruct [:left, :operator, :right]
end

defmodule Lox.Expr.Set do
  @moduledoc false
  defstruct [:object, :name, :value]
end

defmodule Lox.Expr.Super do
  @moduledoc false
  defstruct [:id, :keyword, :method]
end

defmodule Lox.Expr.This do
  @moduledoc false
  defstruct [:id, :keyword]
end

defmodule Lox.Expr.Unary do
  @moduledoc false
  defstruct [:operator, :right]
end

defmodule Lox.Expr.Variable do
  @moduledoc false
  defstruct [:id, :name]
end

defmodule Lox.Stmt.Block do
  @moduledoc false
  defstruct [:statements]
end

defmodule Lox.Stmt.Class do
  @moduledoc "superclass is nil when the class doesn't extend anything."
  defstruct [:name, :superclass, :methods]
end

defmodule Lox.Stmt.Expression do
  @moduledoc false
  defstruct [:expression]
end

defmodule Lox.Stmt.Function do
  @moduledoc false
  defstruct [:name, :params, :body]
end

defmodule Lox.Stmt.If do
  @moduledoc "else_branch is nil when there's no else."
  defstruct [:condition, :then_branch, :else_branch]
end

defmodule Lox.Stmt.Print do
  @moduledoc false
  defstruct [:expression]
end

defmodule Lox.Stmt.Return do
  @moduledoc "value is nil for a bare return."
  defstruct [:keyword, :value]
end

defmodule Lox.Stmt.Var do
  @moduledoc "initializer is nil for `var x;`."
  defstruct [:name, :initializer]
end

defmodule Lox.Stmt.While do
  @moduledoc false
  defstruct [:condition, :body]
end
