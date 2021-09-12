defmodule Server do
  @moduledoc """
  The OTP application. It only starts an empty supervisor: the keyspace and the
  listener need the command line arguments, which only `CLI.main/1` gets, so
  that is where they are started (see `Redis.Listener`).
  """

  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link([], strategy: :one_for_one, name: Server.Supervisor)
  end
end

defmodule CLI do
  @moduledoc "Escript entry point."

  def main(args) do
    {:ok, _apps} = Application.ensure_all_started(:codecrafters_redis)

    args
    |> Redis.Config.from_args()
    |> Redis.Listener.run()

    # Redis.Listener.run/1 never returns, but just in case: keep the VM alive.
    Process.sleep(:infinity)
  end
end
