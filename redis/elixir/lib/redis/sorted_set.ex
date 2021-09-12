defmodule Redis.SortedSet do
  @moduledoc """
  Members ordered by score, with ties broken by member bytes. Scores are floats,
  or :inf / :neg_inf (the BEAM has no infinite floats).
  """

  # Two views of the same members: one to look up a score, one to keep the order.
  defstruct scores: %{}, tree: :gb_sets.new()

  def new, do: %__MODULE__{scores: %{}, tree: :gb_sets.new()}

  @doc "Returns {added_new_member?, set}."
  def add(%__MODULE__{} = set, member, score) do
    tree =
      case Map.fetch(set.scores, member) do
        {:ok, previous} -> :gb_sets.delete_any({order_key(previous), member}, set.tree)
        :error -> set.tree
      end

    new? = not Map.has_key?(set.scores, member)
    tree = :gb_sets.add({order_key(score), member}, tree)
    {new?, %{set | scores: Map.put(set.scores, member, score), tree: tree}}
  end

  @doc "Returns {removed?, set}."
  def remove(%__MODULE__{} = set, member) do
    case Map.fetch(set.scores, member) do
      :error ->
        {false, set}

      {:ok, score} ->
        tree = :gb_sets.delete_any({order_key(score), member}, set.tree)
        {true, %{set | scores: Map.delete(set.scores, member), tree: tree}}
    end
  end

  def score(%__MODULE__{} = set, member), do: Map.get(set.scores, member)

  @doc "Zero-based position, or nil when the member isn't here."
  def rank(%__MODULE__{} = set, member) do
    case Map.fetch(set.scores, member) do
      :error ->
        nil

      {:ok, score} ->
        target = {order_key(score), member}
        set.tree |> :gb_sets.to_list() |> Enum.count(fn element -> element < target end)
    end
  end

  def size(%__MODULE__{} = set), do: map_size(set.scores)

  @doc "Member names from position start to stop, both included."
  def range(%__MODULE__{} = set, start, stop) do
    set.tree
    |> :gb_sets.to_list()
    |> Enum.slice(start..stop//1)
    |> Enum.map(fn {_key, member} -> member end)
  end

  @doc "{member, score} pairs in order."
  def to_list(%__MODULE__{} = set) do
    set.tree
    |> :gb_sets.to_list()
    |> Enum.map(fn {_key, member} -> {member, Map.fetch!(set.scores, member)} end)
  end

  defp order_key(:neg_inf), do: {0, 0.0}
  defp order_key(:inf), do: {2, 0.0}
  defp order_key(score), do: {1, score}
end
