defmodule Redis.Commands.Lists do
  @moduledoc "Lists, including blocking BLPOP."

  alias Redis.{Args, Commands, Db, Num, Resp}

  def rpush(state, _pid, args), do: push(state, args, :back)
  def lpush(state, _pid, args), do: push(state, args, :front)

  defp push(state, args, side) do
    key = Args.at(args, 1)
    values = Enum.drop(args, 2)
    if values == [], do: raise(Redis.WrongArity)

    list = Db.get_typed(state, key, :list) || []

    list =
      case side do
        :back -> list ++ values
        # so LPUSH a b c gives c b a, like Redis
        :front -> Enum.reverse(values, list)
      end

    {:reply, Resp.integer(length(list)), Db.put(state, key, {:list, list})}
  end

  def lrange(state, _pid, args) do
    case Db.get_typed(state, Args.at(args, 1), :list) do
      nil ->
        {:reply, Resp.empty_array(), state}

      list ->
        start = Num.parse_long!(Args.at(args, 2))
        stop = Num.parse_long!(Args.at(args, 3))

        case resolve_range(start, stop, length(list)) do
          nil -> {:reply, Resp.empty_array(), state}
          {first, last} -> {:reply, Resp.bulk_array(Enum.slice(list, first..last//1)), state}
        end
    end
  end

  def llen(state, _pid, args) do
    list = Db.get_typed(state, Args.at(args, 1), :list) || []
    {:reply, Resp.integer(length(list)), state}
  end

  def lpop(state, _pid, args) do
    key = Args.at(args, 1)
    list = Db.get_typed(state, key, :list)

    if length(args) < 3 do
      case list do
        nil ->
          {:reply, Resp.null_bulk(), state}

        list ->
          {[value], state} = remove_first(state, key, list, 1)
          {:reply, Resp.bulk(value), state}
      end
    else
      count = Num.parse_int!(Args.at(args, 2))
      if count < 0, do: Args.error!("ERR value is out of range, must be positive")

      case list do
        nil ->
          {:reply, Resp.null_array(), state}

        list ->
          {taken, state} = remove_first(state, key, list, count)
          {:reply, Resp.bulk_array(taken), state}
      end
    end
  end

  def blpop(state, _pid, args) do
    size = length(args)
    if size < 3, do: raise(Redis.WrongArity)
    keys = Enum.slice(args, 1, size - 2)

    timeout =
      case Num.parse_double(List.last(args)) do
        :error -> Args.error!("ERR timeout is not a float or out of range")
        {:ok, :neg_inf} -> Args.error!("ERR timeout is negative")
        {:ok, :inf} -> :infinity
        # Java turns a NaN deadline into "now": one look, then time out.
        {:ok, :nan} -> 0
        {:ok, seconds} when seconds < 0 -> Args.error!("ERR timeout is negative")
        {:ok, seconds} when seconds == 0 -> :infinity
        {:ok, seconds} -> trunc(Float.ceil(seconds * 1000))
      end

    case try_pop(state, keys) do
      {:ok, reply, state} -> {:reply, reply, state}
      :none -> {:block, {:blpop, keys}, timeout, state}
    end
  end

  @doc """
  Pops from the first of `keys` that has elements. Replicas and the AOF are told
  about it as a plain LPOP: replaying a BLPOP could block them.
  """
  def try_pop(state, keys) do
    found =
      Enum.find_value(keys, fn key ->
        case Db.get_typed(state, key, :list) do
          [_ | _] = list -> {key, list}
          _ -> nil
        end
      end)

    case found do
      nil ->
        :none

      {key, list} ->
        {[value], state} = remove_first(state, key, list, 1)
        state = Commands.record_write(state, ["LPOP", key])
        {:ok, Resp.bulk_array([key, value]), state}
    end
  end

  defp remove_first(state, key, list, count) do
    {taken, rest} = Enum.split(list, count)

    state =
      case rest do
        # Redis never keeps an empty list around
        [] -> state |> Db.remove(key) |> elem(1)
        _ -> Db.put(state, key, {:list, rest})
      end

    {taken, state}
  end

  @doc """
  Turns Redis-style inclusive start and stop indexes, where negative values
  count back from the end, into real ones. Nil means the range is empty.
  """
  def resolve_range(start, stop, length) do
    start = if start < 0, do: max(0, length + start), else: start
    stop = if stop < 0, do: length + stop, else: stop
    stop = min(stop, length - 1)
    if start >= length or start > stop, do: nil, else: {start, stop}
  end
end
