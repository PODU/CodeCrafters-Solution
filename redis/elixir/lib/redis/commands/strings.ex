defmodule Redis.Commands.Strings do
  @moduledoc "Plain string keys, plus the commands that work on any key."

  alias Redis.{Args, Db, Glob, Num, Resp, Text}

  def set(state, _pid, args) do
    key = Args.at(args, 1)
    deadline = options(Enum.drop(args, 3), nil)
    value = Args.at(args, 2)

    state =
      state
      |> Db.put(key, {:string, value})
      |> Db.expire_at(key, deadline)

    {:reply, Resp.ok(), state}
  end

  defp options([], deadline), do: deadline

  defp options([option | rest], _deadline) do
    case Text.upcase(option) do
      "EX" ->
        {seconds, rest} = number(rest)
        options(rest, Db.now() + seconds * 1000)

      "PX" ->
        {millis, rest} = number(rest)
        options(rest, Db.now() + millis)

      _ ->
        Args.error!("ERR syntax error")
    end
  end

  defp number([]), do: raise(Redis.WrongArity)
  defp number([text | rest]), do: {Num.parse_long!(text), rest}

  def get(state, _pid, args),
    do: {:reply, Resp.bulk(Db.get_typed(state, Args.at(args, 1), :string)), state}

  def del(state, _pid, args) do
    keys = Enum.drop(args, 1)
    if keys == [], do: raise(Redis.WrongArity)

    {removed, state} =
      Enum.reduce(keys, {0, state}, fn key, {count, acc} ->
        case Db.remove(acc, key) do
          {true, acc} -> {count + 1, acc}
          {false, acc} -> {count, acc}
        end
      end)

    {:reply, Resp.integer(removed), state}
  end

  def incr(state, _pid, args) do
    key = Args.at(args, 1)

    value =
      case Db.get_typed(state, key, :string) do
        nil ->
          1

        text ->
          case Num.parse_long(text) do
            {:ok, n} when n < 9_223_372_036_854_775_807 -> n + 1
            _ -> Args.error!("ERR value is not an integer or out of range")
          end
      end

    {:reply, Resp.integer(value), Db.put(state, key, {:string, Integer.to_string(value)})}
  end

  def type(state, _pid, args), do: {:reply, Resp.simple(Db.type_of(state, Args.at(args, 1))), state}

  def keys(state, _pid, args) do
    pattern = Glob.compile(Args.at(args, 1))
    matches = Enum.filter(Db.keys(state), &Glob.matches_compiled?(pattern, &1))
    {:reply, Resp.bulk_array(matches), state}
  end
end
