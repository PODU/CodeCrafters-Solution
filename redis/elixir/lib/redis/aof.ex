defmodule Redis.Aof do
  @moduledoc """
  The append-only file: every write, in the same format clients send it, so it
  can be replayed after a restart. A manifest next to it says which file is the
  one currently being written to.
  """

  alias Redis.{Client, Commands, Config, Resp, Text}

  @doc "Loads the AOF when it's switched on, and the RDB snapshot otherwise."
  def restore(state) do
    config = state.config

    if Config.append_only?(config) do
      {fd, contents} = open(config)
      state = %{state | replaying: true, clients: Map.put(state.clients, :aof, %Client{authenticated: true})}
      state = replay(contents, state)

      %{
        state
        | replaying: false,
          clients: Map.delete(state.clients, :aof),
          aof: fd,
          aof_sync: String.downcase(config["appendfsync"]) == "always"
      }
    else
      Redis.Rdb.load_file(state, Path.join(config["dir"], config["dbfilename"]))
    end
  end

  @doc "Sets up the directory, manifest and file if they're missing. Returns {fd, existing contents}."
  def open(config) do
    directory = Path.join(config["dir"], config["appenddirname"])
    base_name = config["appendfilename"]
    manifest = Path.join(directory, base_name <> ".manifest")

    file_name =
      if File.exists?(manifest) do
        incremental_file(File.read!(manifest), base_name)
      else
        File.mkdir_p!(directory)
        file_name = base_name <> ".1.incr.aof"
        File.write!(Path.join(directory, file_name), "")
        File.write!(manifest, "file " <> file_name <> " seq 1 type i\n")
        file_name
      end

    path = Path.join(directory, file_name)

    contents =
      case File.read(path) do
        {:ok, data} -> data
        {:error, _} -> ""
      end

    {:ok, fd} = :file.open(path, [:append, :binary, :raw])
    {fd, contents}
  end

  @doc "Appends one write. With appendfsync always it is on disk before the client hears back."
  def append(%{aof: nil} = state, _command), do: state

  def append(state, command) do
    :ok = :file.write(state.aof, Resp.bulk_array(command))
    if state.aof_sync, do: :ok = :file.sync(state.aof)
    state
  end

  # Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i
  defp incremental_file(manifest, base_name) do
    found =
      manifest
      |> String.split(["\r\n", "\n"])
      |> Enum.reduce(nil, fn line, found ->
        case fields(Text.words(line), nil, nil) do
          {name, "i"} when name != nil -> name
          _ -> found
        end
      end)

    found || base_name <> ".1.incr.aof"
  end

  defp fields(["file", name | rest], _name, type), do: fields(rest, name, type)
  defp fields(["type", type | rest], name, _type), do: fields(rest, name, type)
  defp fields([_key, _value | rest], name, type), do: fields(rest, name, type)
  defp fields(_rest, name, type), do: {name, type}

  # A crash can leave half a command at the end. Everything before it still counts.
  defp replay(contents, state) do
    case Resp.parse(contents) do
      {:ok, [], rest} ->
        replay(rest, state)

      {:ok, command, rest} ->
        state =
          case Commands.execute(state, :aof, command) do
            {:reply, _reply, state} -> state
            {:block, _spec, _timeout, state} -> state
          end

        replay(rest, state)

      _incomplete_or_error ->
        state
    end
  end
end
