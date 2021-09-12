defmodule Redis.Store do
  @moduledoc """
  The one process that owns all server state. Like real Redis, only one command
  runs at a time, which keeps every command atomic without any locking.

  The store also does all the writing to client sockets, so a reply, a pub/sub
  message and a propagated write can never overtake each other. A connection's
  call returns once its reply has been written; for blocking commands that call
  is answered later (see `Redis.Blocking`).
  """

  use GenServer

  alias Redis.{Aof, Blocking, Client, Commands, Replication, State}
  alias Redis.Commands.{Acl, PubSub}

  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @doc "Registers the calling process as a client connection on `socket`."
  def connect(socket), do: GenServer.call(__MODULE__, {:connect, socket}, :infinity)

  @doc "Registers the calling process as our master: no auth, and nothing is sent back."
  def connect_master, do: GenServer.call(__MODULE__, :connect_master, :infinity)

  @doc "Runs a command for the calling connection. Returns once its reply has been written."
  def command(args), do: GenServer.call(__MODULE__, {:command, args}, :infinity)

  @doc "Applies a command streamed from our master."
  def from_master(args), do: GenServer.call(__MODULE__, {:from_master, args}, :infinity)

  @doc "Loads the snapshot a master sends after FULLRESYNC."
  def load_snapshot(bytes), do: GenServer.call(__MODULE__, {:load_snapshot, bytes}, :infinity)

  @impl true
  def init(config) do
    state = %State{config: config, is_replica: Redis.Config.replica_of(config) != nil}
    {:ok, Aof.restore(state)}
  end

  @impl true
  def handle_call({:connect, socket}, {pid, _tag}, state) do
    Process.monitor(pid)
    client = %Client{socket: socket, authenticated: Acl.passwordless_login?(state)}
    {:reply, :ok, Commands.put_client(state, pid, client)}
  end

  def handle_call(:connect_master, {pid, _tag}, state) do
    Process.monitor(pid)
    {:reply, :ok, Commands.put_client(state, pid, %Client{authenticated: true})}
  end

  def handle_call({:command, args}, {pid, _tag} = from, state) do
    if Map.has_key?(state.clients, pid) do
      case Commands.handle(state, pid, args) do
        {:reply, reply, state} ->
          Commands.deliver(state, pid, reply)
          {:reply, :ok, Blocking.serve(state)}

        {:block, spec, timeout, state} ->
          {:noreply, state |> Blocking.add(pid, from, spec, timeout) |> Blocking.serve()}
      end
    else
      {:reply, :unknown_client, state}
    end
  end

  def handle_call({:from_master, args}, {pid, _tag}, state) do
    if Map.has_key?(state.clients, pid) do
      state =
        case Commands.execute(state, pid, args) do
          {:reply, _reply, state} -> state
          {:block, _spec, _timeout, state} -> state
        end

      {:reply, :ok, Blocking.serve(state)}
    else
      {:reply, :unknown_client, state}
    end
  end

  def handle_call({:load_snapshot, bytes}, _from, state),
    do: {:reply, :ok, Redis.Rdb.load(state, bytes)}

  @impl true
  def handle_info({:waiter_timeout, id}, state), do: {:noreply, Blocking.timed_out(state, id)}

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    state =
      %{state | clients: Map.delete(state.clients, pid)}
      |> PubSub.forget(pid)
      |> Replication.forget(pid)
      |> Blocking.forget(pid)

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}
end
