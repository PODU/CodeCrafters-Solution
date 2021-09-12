defmodule Redis.Commands.Basic do
  @moduledoc "Commands about the server itself rather than any data."

  alias Redis.{Args, Commands, Config, Replication, Resp, Text}

  def ping(state, pid, args) do
    reply =
      cond do
        Commands.client(state, pid).channels != [] ->
          Resp.bulk_array(["pong", Enum.at(args, 1, "")])

        length(args) > 1 ->
          Resp.bulk(Enum.at(args, 1))

        true ->
          Resp.simple("PONG")
      end

    {:reply, reply, state}
  end

  def echo(state, _pid, args), do: {:reply, Resp.bulk(Args.at(args, 1)), state}

  def config(state, _pid, args) do
    subcommand = Args.at(args, 1)

    if Text.upcase(subcommand) != "GET" do
      Args.error!("ERR CONFIG subcommand '" <> subcommand <> "' isn't supported")
    end

    pairs =
      args
      |> Enum.drop(2)
      |> Enum.flat_map(fn name ->
        case Config.get(state.config, name) do
          nil -> []
          value -> [name, value]
        end
      end)

    {:reply, Resp.bulk_array(pairs), state}
  end

  def info(state, _pid, _args), do: {:reply, Resp.bulk(Replication.info(state)), state}

  # redis-cli asks for command docs when it connects. An empty answer keeps it happy.
  def command(state, _pid, _args), do: {:reply, Resp.empty_array(), state}
end
