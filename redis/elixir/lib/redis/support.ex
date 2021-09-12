defmodule Redis.CommandError do
  @moduledoc "Raised from inside a command. The message goes back to the client as an error reply."
  defexception message: "ERR"

  def wrong_type do
    %__MODULE__{message: "WRONGTYPE Operation against a key holding the wrong kind of value"}
  end
end

defmodule Redis.WrongArity do
  @moduledoc "Raised when a command is missing arguments."
  defexception message: "wrong number of arguments"
end

defmodule Redis.NotInteger do
  @moduledoc "Raised when an argument that must be an integer isn't one."
  defexception message: "value is not an integer or out of range"
end

defmodule Redis.Args do
  @moduledoc "Positional access to command arguments."

  @doc "The argument at index `i`, or a wrong-number-of-arguments error."
  def at(args, i) do
    case Enum.at(args, i) do
      nil -> raise Redis.WrongArity
      value -> value
    end
  end

  def error!(message), do: raise(Redis.CommandError, message: message)
end

defmodule Redis.Text do
  @moduledoc "Byte-wise ASCII case mapping, safe on arbitrary binaries."

  def upcase(text) do
    for <<c <- text>>, into: <<>>, do: <<if(c >= ?a and c <= ?z, do: c - 32, else: c)>>
  end

  def downcase(text) do
    for <<c <- text>>, into: <<>>, do: <<if(c >= ?A and c <= ?Z, do: c + 32, else: c)>>
  end

  @whitespace [" ", "\t", "\n", "\r", <<11>>, "\f"]

  @doc "Splits on runs of whitespace, dropping empty words."
  def words(text), do: :binary.split(text, @whitespace, [:global, :trim_all])
end
