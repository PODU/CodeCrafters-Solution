defmodule Redis.Listener do
  @moduledoc "Starts the store, listens, connects to the master if we're a replica, and accepts clients forever."

  alias Redis.Config

  def run(config) do
    {:ok, _store} = Supervisor.start_child(Server.Supervisor, {Redis.Store, config})

    port = Config.port(config)

    # The tester restarts us constantly, and reuseaddr stops "address already in use".
    {:ok, listener} =
      :gen_tcp.listen(port, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        nodelay: true,
        backlog: 1024
      ])

    case Config.replica_of(config) do
      nil ->
        :ok

      master ->
        [host, master_port | _] = Redis.Text.words(master)
        spawn(fn -> Redis.ReplicaLink.run(host, String.to_integer(master_port), port) end)
    end

    accept(listener)
  end

  defp accept(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        pid =
          spawn(fn ->
            receive do
              :go -> Redis.Connection.serve(socket)
            end
          end)

        _ = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)

      {:error, reason} ->
        IO.puts("accept failed: #{inspect(reason)}")
    end

    accept(listener)
  end
end
