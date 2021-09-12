defmodule Redis.Commands.SortedSets do
  @moduledoc "Sorted set commands."

  alias Redis.{Args, Db, Num, Resp, SortedSet, Text}
  alias Redis.Commands.Lists

  def zadd(state, _pid, args) do
    key = Args.at(args, 1)
    pairs = Enum.drop(args, 2)
    if pairs == [] or rem(length(pairs), 2) != 0, do: raise(Redis.WrongArity)

    # Parse every score first so a bad one leaves the set untouched.
    scored = for [score, member] <- Enum.chunk_every(pairs, 2), do: {parse_score(score), member}

    set = Db.get_typed(state, key, :zset) || SortedSet.new()

    {added, set} =
      Enum.reduce(scored, {0, set}, fn {score, member}, {count, acc} ->
        case SortedSet.add(acc, member, score) do
          {true, acc} -> {count + 1, acc}
          {false, acc} -> {count, acc}
        end
      end)

    {:reply, Resp.integer(added), Db.put(state, key, {:zset, set})}
  end

  def zrank(state, _pid, args) do
    rank =
      case Db.get_typed(state, Args.at(args, 1), :zset) do
        nil -> nil
        set -> SortedSet.rank(set, Args.at(args, 2))
      end

    {:reply, if(rank == nil, do: Resp.null_bulk(), else: Resp.integer(rank)), state}
  end

  def zrange(state, _pid, args) do
    case Db.get_typed(state, Args.at(args, 1), :zset) do
      nil ->
        {:reply, Resp.empty_array(), state}

      set ->
        start = Num.parse_long!(Args.at(args, 2))
        stop = Num.parse_long!(Args.at(args, 3))

        case Lists.resolve_range(start, stop, SortedSet.size(set)) do
          nil -> {:reply, Resp.empty_array(), state}
          {first, last} -> {:reply, Resp.bulk_array(SortedSet.range(set, first, last)), state}
        end
    end
  end

  def zcard(state, _pid, args) do
    size =
      case Db.get_typed(state, Args.at(args, 1), :zset) do
        nil -> 0
        set -> SortedSet.size(set)
      end

    {:reply, Resp.integer(size), state}
  end

  def zscore(state, _pid, args) do
    score =
      case Db.get_typed(state, Args.at(args, 1), :zset) do
        nil -> nil
        set -> SortedSet.score(set, Args.at(args, 2))
      end

    {:reply, Resp.bulk(if(score == nil, do: nil, else: Num.format_number(score))), state}
  end

  def zrem(state, _pid, args) do
    key = Args.at(args, 1)

    case Db.get_typed(state, key, :zset) do
      nil ->
        {:reply, Resp.integer(0), state}

      set ->
        {removed, set} =
          args
          |> Enum.drop(2)
          |> Enum.reduce({0, set}, fn member, {count, acc} ->
            case SortedSet.remove(acc, member) do
              {true, acc} -> {count + 1, acc}
              {false, acc} -> {count, acc}
            end
          end)

        state =
          cond do
            SortedSet.size(set) == 0 -> state |> Db.remove(key) |> elem(1)
            removed > 0 -> Db.put(state, key, {:zset, set})
            true -> state
          end

        {:reply, Resp.integer(removed), state}
    end
  end

  defp parse_score(text) do
    case Text.downcase(text) do
      lowered when lowered in ["inf", "+inf"] ->
        :inf

      "-inf" ->
        :neg_inf

      _ ->
        case Num.parse_double(text) do
          {:ok, :nan} -> Args.error!("ERR value is not a valid float")
          {:ok, score} -> score
          :error -> Args.error!("ERR value is not a valid float")
        end
    end
  end
end
