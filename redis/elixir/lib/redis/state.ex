defmodule Redis.Client do
  @moduledoc "Everything we track about one connection."

  defstruct socket: nil,
            authenticated: false,
            username: "default",
            # Commands waiting for EXEC, newest first. Nil when not inside MULTI.
            queued: nil,
            # Set when something sent during MULTI couldn't be queued, which dooms the EXEC.
            rejected: false,
            # Key => the version it had when WATCH was called.
            watched: %{},
            # Subscribed channels, in subscription order.
            channels: [],
            # For a replica connected to us: how far into our stream it says it has got.
            ack_offset: 0
end

defmodule Redis.State do
  @moduledoc "All server state. Owned by the Redis.Store process, so every command is atomic."

  defstruct config: %{},
            # The keyspace: key => {:string | :list | :zset | :stream, value}
            db: %{},
            # key => absolute deadline in unix milliseconds
            expires: %{},
            # Bumped on every change to a key. WATCH remembers these, and EXEC compares.
            versions: %{},
            # Connection pid (or :aof while replaying) => %Redis.Client{}
            clients: %{},
            # Username => %{nopass: boolean, passwords: [sha256 hex]}
            users: %{"default" => %{nopass: true, passwords: []}},
            # Channel => subscriber pids, in subscription order
            channels: %{},
            # Pids of replica connections, in PSYNC order
            replicas: [],
            # How many bytes we've streamed to replicas since starting up.
            offset: 0,
            is_replica: false,
            aof: nil,
            aof_sync: false,
            # While replaying the AOF, writes must not be appended to it all over again.
            replaying: false,
            # Blocked clients (BLPOP, XREAD BLOCK, WAIT), longest-waiting first.
            waiters: [],
            next_waiter: 0
end
