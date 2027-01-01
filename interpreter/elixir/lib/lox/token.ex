defmodule Lox.Token do
  @moduledoc """
  A token from the scanner. `type` is an upper-case atom such as `:LEFT_PAREN`,
  so it prints as the name the tests expect. `literal` holds the value of
  NUMBER and STRING tokens and is nil for everything else.
  """
  @enforce_keys [:type, :lexeme, :line]
  defstruct [:type, :lexeme, :literal, :line]
end
