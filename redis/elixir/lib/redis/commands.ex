defmodule Redis.Commands do
  @moduledoc """
  Routes each command to its handler, after the checks that apply to all of
  them: auth, subscribed mode and transactions. Also logs writes to the AOF and
  replicas.

  Handlers take `(state, pid, args)` and return either `{:reply, binary | nil, state}`
  (nil = send nothing) or `{:block, spec, timeout, state}` for a command that has
  to wait (see `Redis.Blocking`); timeout is milliseconds or `:infinity`.
  """

  alias Redis.{Aof, Blocking, Client, Db, Replication, Resp, Text}
  alias Redis.Commands.{Acl, Basic, Bitmaps, Geo, Lists, PubSub, SortedSets, Streams, Strings}

  # These change data, so they get copied to replicas and the AOF.
  @writes ~w(SET DEL INCR RPUSH LPUSH LPOP XADD ZADD ZREM GEOADD SETBIT BITOP)

  @allowed_while_subscribed ~w(SUBSCRIBE UNSUBSCRIBE PSUBSCRIBE PUNSUBSCRIBE PING QUIT RESET)

  defp handler("PING"), do: &Basic.ping/3
  defp handler("ECHO"), do: &Basic.echo/3
  defp handler("CONFIG"), do: &Basic.config/3
  defp handler("INFO"), do: &Basic.info/3
  defp handler("COMMAND"), do: &Basic.command/3
  defp handler("SET"), do: &Strings.set/3
  defp handler("GET"), do: &Strings.get/3
  defp handler("DEL"), do: &Strings.del/3
  defp handler("INCR"), do: &Strings.incr/3
  defp handler("TYPE"), do: &Strings.type/3
  defp handler("KEYS"), do: &Strings.keys/3
  defp handler("SETBIT"), do: &Bitmaps.setbit/3
  defp handler("GETBIT"), do: &Bitmaps.getbit/3
  defp handler("STRLEN"), do: &Bitmaps.strlen/3
  defp handler("BITCOUNT"), do: &Bitmaps.bitcount/3
  defp handler("BITOP"), do: &Bitmaps.bitop/3
  defp handler("RPUSH"), do: &Lists.rpush/3
  defp handler("LPUSH"), do: &Lists.lpush/3
  defp handler("LRANGE"), do: &Lists.lrange/3
  defp handler("LLEN"), do: &Lists.llen/3
  defp handler("LPOP"), do: &Lists.lpop/3
  defp handler("BLPOP"), do: &Lists.blpop/3
  defp handler("XADD"), do: &Streams.xadd/3
  defp handler("XRANGE"), do: &Streams.xrange/3
  defp handler("XREAD"), do: &Streams.xread/3
  defp handler("ZADD"), do: &SortedSets.zadd/3
  defp handler("ZRANK"), do: &SortedSets.zrank/3
  defp handler("ZRANGE"), do: &SortedSets.zrange/3
  defp handler("ZCARD"), do: &SortedSets.zcard/3
  defp handler("ZSCORE"), do: &SortedSets.zscore/3
  defp handler("ZREM"), do: &SortedSets.zrem/3
  defp handler("GEOADD"), do: &Geo.geoadd/3
  defp handler("GEOPOS"), do: &Geo.geopos/3
  defp handler("GEODIST"), do: &Geo.geodist/3
  defp handler("GEOSEARCH"), do: &Geo.geosearch/3
  defp handler("SUBSCRIBE"), do: &PubSub.subscribe/3
  defp handler("UNSUBSCRIBE"), do: &PubSub.unsubscribe/3
  defp handler("PUBLISH"), do: &PubSub.publish/3
  defp handler("ACL"), do: &Acl.acl/3
  defp handler("AUTH"), do: &Acl.auth/3
  defp handler("REPLCONF"), do: &Replication.replconf/3
  defp handler("PSYNC"), do: &Replication.psync/3
  defp handler("WAIT"), do: &Replication.wait/3
  defp handler(_name), do: nil

  def client(state, pid), do: Map.fetch!(state.clients, pid)

  def put_client(state, pid, %Client{} = client),
    do: %{state | clients: Map.put(state.clients, pid, client)}

  @doc "Writes bytes to a client's socket, if it has one."
  def deliver(_state, _pid, nil), do: :ok

  def deliver(state, pid, bytes) do
    case Map.get(state.clients, pid) do
      %Client{socket: socket} when socket != nil ->
        _ = :gen_tcp.send(socket, bytes)
        :ok

      _ ->
        :ok
    end
  end

  @doc "A command from a client connection."
  def handle(state, _pid, []), do: {:reply, nil, state}

  def handle(state, pid, [first | _] = args) do
    name = Text.upcase(first)
    client = client(state, pid)

    cond do
      not client.authenticated and name != "AUTH" ->
        {:reply, Resp.error("NOAUTH Authentication required."), state}

      client.channels != [] and name not in @allowed_while_subscribed ->
        {:reply,
         Resp.error(
           "ERR Can't execute '" <>
             Text.downcase(first) <>
             "': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context"
         ), state}

      true ->
        transaction(state, pid, client, name, args)
    end
  end

  defp transaction(state, pid, client, "MULTI", _args) do
    if client.queued != nil do
      {:reply, Resp.error("ERR MULTI calls can not be nested"), state}
    else
      {:reply, Resp.ok(), put_client(state, pid, %{client | queued: [], rejected: false})}
    end
  end

  defp transaction(state, pid, client, "EXEC", _args), do: exec(state, pid, client)

  defp transaction(state, pid, client, "DISCARD", _args) do
    if client.queued == nil do
      {:reply, Resp.error("ERR DISCARD without MULTI"), state}
    else
      {:reply, Resp.ok(), put_client(state, pid, %{client | queued: nil, watched: %{}})}
    end
  end

  defp transaction(state, pid, client, "WATCH", args) do
    cond do
      client.queued != nil ->
        {:reply, Resp.error("ERR WATCH inside MULTI is not allowed"), state}

      length(args) < 2 ->
        {:reply, Resp.error("ERR wrong number of arguments for 'watch' command"), state}

      true ->
        watched =
          Enum.reduce(tl(args), client.watched, fn key, acc ->
            Map.put(acc, key, Db.version(state, key))
          end)

        {:reply, Resp.ok(), put_client(state, pid, %{client | watched: watched})}
    end
  end

  defp transaction(state, pid, client, "UNWATCH", _args),
    do: {:reply, Resp.ok(), put_client(state, pid, %{client | watched: %{}})}

  defp transaction(state, pid, client, name, [first | _] = args) do
    cond do
      client.queued == nil ->
        execute(state, pid, args)

      handler(name) == nil ->
        # Redis refuses the whole transaction once a command in it can't even be queued.
        {:reply, Resp.error("ERR unknown command '" <> first <> "'"),
         put_client(state, pid, %{client | rejected: true})}

      true ->
        {:reply, Resp.simple("QUEUED"), put_client(state, pid, %{client | queued: [args | client.queued]})}
    end
  end

  defp exec(state, pid, client) do
    cond do
      client.queued == nil ->
        {:reply, Resp.error("ERR EXEC without MULTI"), state}

      client.rejected ->
        state = put_client(state, pid, %{client | queued: nil, watched: %{}})
        {:reply, Resp.error("EXECABORT Transaction discarded because of previous errors."), state}

      true ->
        queued = Enum.reverse(client.queued)

        # Any change to a watched key since WATCH, even setting it back to the
        # same value, means the transaction was built on stale data.
        stale = Enum.any?(client.watched, fn {key, version} -> Db.version(state, key) != version end)
        state = put_client(state, pid, %{client | queued: nil, watched: %{}})

        if stale do
          {:reply, Resp.null_array(), state}
        else
          {replies, state} =
            Enum.map_reduce(queued, state, fn command, acc ->
              case execute(acc, pid, command) do
                {:reply, nil, acc} -> {Resp.null_bulk(), acc}
                {:reply, reply, acc} -> {reply, acc}
                # Nothing can block inside a transaction: it times out at once.
                {:block, spec, _timeout, acc} -> {Blocking.timeout_reply(acc, spec), acc}
              end
            end)

          {:reply, Resp.array(replies), state}
        end
    end
  end

  @doc "Runs a single command, with no auth or transaction checks (also used for the AOF and our master)."
  def execute(state, _pid, []), do: {:reply, nil, state}

  def execute(state, pid, [first | _] = args) do
    name = Text.upcase(first)

    case handler(name) do
      nil ->
        {:reply, Resp.error("ERR unknown command '" <> first <> "'"), state}

      fun ->
        case run(fun, state, pid, args, name) do
          {:reply, reply, new_state} when name in @writes ->
            if Resp.error?(reply),
              do: {:reply, reply, new_state},
              else: {:reply, reply, record_write(new_state, args)}

          result ->
            result
        end
    end
  end

  defp run(fun, state, pid, args, name) do
    fun.(state, pid, args)
  rescue
    e in Redis.CommandError ->
      {:reply, Resp.error(e.message), state}

    Redis.WrongArity ->
      {:reply, Resp.error("ERR wrong number of arguments for '" <> Text.downcase(name) <> "' command"),
       state}

    Redis.NotInteger ->
      {:reply, Resp.error("ERR value is not an integer or out of range"), state}

    e ->
      IO.puts("Error running #{inspect(name)}: #{Exception.message(e)}")
      {:reply, Resp.error("ERR " <> Exception.message(e)), state}
  end

  @doc "Hands a write to the AOF and to any replicas."
  def record_write(%{replaying: true} = state, _command), do: state

  def record_write(state, command) do
    state
    |> Aof.append(command)
    |> Replication.propagate(command)
  end
end
