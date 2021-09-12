defmodule Redis.Config do
  @moduledoc """
  Startup settings. Anything passed as `--name value` lands here (name
  lowercased) and can be read back with CONFIG GET.
  """

  def from_args(args) do
    defaults = %{
      "port" => "6379",
      "dir" => File.cwd!(),
      "dbfilename" => "dump.rdb",
      "appendonly" => "no",
      "appenddirname" => "appendonlydir",
      "appendfilename" => "appendonly.aof",
      "appendfsync" => "everysec"
    }

    pairs(args, defaults)
  end

  defp pairs([name, value | rest], config) do
    config =
      case name do
        "--" <> setting -> Map.put(config, String.downcase(setting), value)
        _ -> config
      end

    pairs(rest, config)
  end

  defp pairs(_rest, config), do: config

  @doc "Nil for settings we've never heard of."
  def get(config, name), do: Map.get(config, String.downcase(name))

  def port(config), do: String.to_integer(String.trim(config["port"]))

  def append_only?(config), do: String.downcase(config["appendonly"]) == "yes"

  @doc "\"host port\" when we're a replica, otherwise nil."
  def replica_of(config), do: config["replicaof"]
end
