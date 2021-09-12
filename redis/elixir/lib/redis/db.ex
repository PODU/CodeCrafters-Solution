defmodule Redis.Db do
  @moduledoc """
  The keyspace, as pure functions over `Redis.State`. Values are tagged:
  `{:string, binary}`, `{:list, list}`, `{:zset, %Redis.SortedSet{}}` or
  `{:stream, map}`. Expiry is checked lazily on every read.
  """

  alias Redis.State

  def now, do: System.os_time(:millisecond)

  @doc "The tagged value, or nil if the key is missing or has expired."
  def get(%State{} = state, key) do
    case Map.fetch(state.db, key) do
      :error -> nil
      {:ok, value} -> if expired?(state, key), do: nil, else: value
    end
  end

  @doc "The untagged value of the given type, nil when missing, WRONGTYPE for another type."
  def get_typed(state, key, type) do
    case get(state, key) do
      nil -> nil
      {^type, value} -> value
      _other -> raise Redis.CommandError.wrong_type()
    end
  end

  @doc "Stores a value and leaves any live expiry alone. SET clears it separately."
  def put(state, key, {_type, _value} = tagged) do
    state =
      if expired?(state, key),
        do: %{state | expires: Map.delete(state.expires, key)},
        else: state

    touch(%{state | db: Map.put(state.db, key, tagged)}, key)
  end

  def expire_at(state, key, nil), do: %{state | expires: Map.delete(state.expires, key)}
  def expire_at(state, key, deadline), do: %{state | expires: Map.put(state.expires, key, deadline)}

  @doc "Returns {existed?, state}."
  def remove(state, key) do
    existed = get(state, key) != nil
    state = %{state | db: Map.delete(state.db, key), expires: Map.delete(state.expires, key)}
    if existed, do: {true, touch(state, key)}, else: {false, state}
  end

  def touch(state, key), do: %{state | versions: Map.update(state.versions, key, 1, &(&1 + 1))}

  def version(state, key), do: Map.get(state.versions, key, 0)

  def keys(state), do: for({key, _value} <- state.db, not expired?(state, key), do: key)

  def type_of(state, key) do
    case get(state, key) do
      nil -> "none"
      {:string, _} -> "string"
      {:list, _} -> "list"
      {:zset, _} -> "zset"
      {:stream, _} -> "stream"
    end
  end

  defp expired?(state, key) do
    case Map.fetch(state.expires, key) do
      {:ok, deadline} -> deadline <= now()
      :error -> false
    end
  end
end
