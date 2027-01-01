defmodule Lox.Environment do
  @moduledoc """
  One scope's variables plus a link to the enclosing scope. Closures share
  environments and see each other's assignments, so an environment is mutable
  state: it's a reference, and its `{enclosing, values}` pair lives in the
  process dictionary under `{:lox_env, ref}`.
  """
  alias Lox.Runtime

  def new(enclosing) do
    ref = make_ref()
    Process.put({:lox_env, ref}, {enclosing, %{}})
    ref
  end

  @doc "Redefining is fine. At the top level, var a = 1; var a = 2; is allowed."
  def define(env, name, value) do
    {enclosing, values} = Process.get({:lox_env, env})
    Process.put({:lox_env, env}, {enclosing, Map.put(values, name, value)})
    :ok
  end

  @doc "Dynamic lookup through the chain. Only used for globals; locals go through get_at."
  def get(env, name) do
    {enclosing, values} = Process.get({:lox_env, env})

    case Map.fetch(values, name.lexeme) do
      {:ok, value} -> value
      :error when enclosing != nil -> get(enclosing, name)
      :error -> Runtime.error(name, "Undefined variable '" <> name.lexeme <> "'.")
    end
  end

  def assign(env, name, value) do
    {enclosing, values} = Process.get({:lox_env, env})

    cond do
      Map.has_key?(values, name.lexeme) ->
        Process.put({:lox_env, env}, {enclosing, Map.put(values, name.lexeme, value)})
        :ok

      enclosing != nil ->
        assign(enclosing, name, value)

      true ->
        Runtime.error(name, "Undefined variable '" <> name.lexeme <> "'.")
    end
  end

  def get_at(env, distance, name) do
    {_enclosing, values} = Process.get({:lox_env, ancestor(env, distance)})
    Map.get(values, name)
  end

  def assign_at(env, distance, name, value), do: define(ancestor(env, distance), name, value)

  defp ancestor(env, 0), do: env

  defp ancestor(env, distance) do
    {enclosing, _values} = Process.get({:lox_env, env})
    ancestor(enclosing, distance - 1)
  end
end
