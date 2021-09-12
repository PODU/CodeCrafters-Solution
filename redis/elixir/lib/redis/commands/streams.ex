defmodule Redis.Commands.Streams do
  @moduledoc """
  Streams. A stream is `%{entries: [{id, fields}], last: id}` with entries
  newest first; an id is `{millis, sequence}`, so tuples compare in ID order.
  """

  alias Redis.{Args, Db, Num, Resp, Text}

  @zero {0, 0}
  @max {9_223_372_036_854_775_807, 9_223_372_036_854_775_807}

  def xadd(state, _pid, args) do
    key = Args.at(args, 1)
    fields = Enum.drop(args, 3)
    if fields == [] or rem(length(fields), 2) != 0, do: raise(Redis.WrongArity)

    stream = Db.get_typed(state, key, :stream)
    # Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
    id = next_id(Args.at(args, 2), if(stream, do: stream.last, else: @zero))
    stream = stream || %{entries: [], last: @zero}
    stream = %{stream | entries: [{id, fields} | stream.entries], last: id}
    {:reply, Resp.bulk(format_id(id)), Db.put(state, key, {:stream, stream})}
  end

  # Handles the three ways to give an ID: 5-3, 5-* and *.
  defp next_id("*", {last_millis, last_sequence} = last) do
    millis = max(Db.now(), last_millis)
    validate({millis, if(millis == last_millis, do: last_sequence + 1, else: 0)}, last)
  end

  defp next_id(requested, {last_millis, last_sequence} = last) do
    {millis_text, sequence_text} =
      case :binary.split(requested, "-") do
        [millis, sequence] -> {millis, sequence}
        [millis] -> {millis, "0"}
      end

    millis = parse_part(millis_text)

    sequence =
      cond do
        sequence_text != "*" -> parse_part(sequence_text)
        millis == last_millis -> last_sequence + 1
        # Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
        millis == 0 -> 1
        true -> 0
      end

    validate({millis, sequence}, last)
  end

  defp validate(@zero, _last),
    do: Args.error!("ERR The ID specified in XADD must be greater than 0-0")

  defp validate(id, last) when id <= last,
    do: Args.error!("ERR The ID specified in XADD is equal or smaller than the target stream top item")

  defp validate(id, _last), do: id

  def xrange(state, _pid, args) do
    stream = Db.get_typed(state, Args.at(args, 1), :stream)
    first = parse_bound(Args.at(args, 2), false)
    last = parse_bound(Args.at(args, 3), true)

    case stream do
      nil ->
        {:reply, Resp.empty_array(), state}

      stream ->
        matches =
          for {id, _fields} = entry <- Enum.reverse(stream.entries),
              id >= first and id <= last,
              do: encode(entry)

        {:reply, Resp.array(matches), state}
    end
  end

  @doc "XREAD [BLOCK ms] [COUNT n] STREAMS key1 key2 ... id1 id2 ..."
  def xread(state, _pid, args) do
    {block, streams_at} = options(args, 1, nil)
    remaining = length(args) - streams_at - 1

    if streams_at < 0 or remaining == 0 or rem(remaining, 2) != 0 do
      Args.error!(
        "ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified."
      )
    end

    count = div(remaining, 2)
    keys = Enum.slice(args, streams_at + 1, count)
    ids = Enum.slice(args, streams_at + 1 + count, count)

    after_ids =
      Enum.zip_with(keys, ids, fn key, id ->
        # $ means "only what arrives from now on", so pin it to today's last ID.
        if id == "$" do
          case Db.get_typed(state, key, :stream) do
            nil -> @zero
            stream -> stream.last
          end
        else
          parse_bound(id, false)
        end
      end)

    case new_entries(state, keys, after_ids) do
      [] ->
        cond do
          block == nil or block < 0 -> {:reply, Resp.null_array(), state}
          block == 0 -> {:block, {:xread, keys, after_ids}, :infinity, state}
          true -> {:block, {:xread, keys, after_ids}, block, state}
        end

      found ->
        {:reply, Resp.array(found), state}
    end
  end

  defp options(args, i, block) do
    case Enum.at(args, i) do
      nil ->
        {block, -1}

      option ->
        case Text.upcase(option) do
          "BLOCK" -> options(args, i + 2, Num.parse_long!(Args.at(args, i + 1)))
          # accepted, but we always return everything
          "COUNT" -> options(args, i + 2, block)
          "STREAMS" -> {block, i}
          _ -> Args.error!("ERR syntax error")
        end
    end
  end

  @doc "Encoded [key, entries] pairs for every stream with entries after its ID."
  def new_entries(state, keys, after_ids) do
    keys
    |> Enum.zip(after_ids)
    |> Enum.flat_map(fn {key, after_id} ->
      case Db.get_typed(state, key, :stream) do
        nil ->
          []

        stream ->
          entries =
            for {id, _fields} = entry <- Enum.reverse(stream.entries),
                id > after_id,
                do: encode(entry)

          if entries == [],
            do: [],
            else: [Resp.array([Resp.bulk(key), Resp.array(entries)])]
      end
    end)
  end

  # Range ends: - and + for the very start and end, and a bare time means all of its sequences.
  defp parse_bound("-", _is_end), do: @zero
  defp parse_bound("+", _is_end), do: @max

  defp parse_bound(text, is_end) do
    case :binary.split(text, "-") do
      [millis] -> {parse_part(millis), if(is_end, do: elem(@max, 1), else: 0)}
      [millis, sequence] -> {parse_part(millis), parse_part(sequence)}
    end
  end

  defp parse_part(text) do
    case Num.parse_long(text) do
      {:ok, value} when value >= 0 -> value
      _ -> Args.error!("ERR Invalid stream ID specified as stream command argument")
    end
  end

  defp format_id({millis, sequence}), do: Integer.to_string(millis) <> "-" <> Integer.to_string(sequence)

  defp encode({id, fields}), do: Resp.array([Resp.bulk(format_id(id)), Resp.bulk_array(fields)])
end
