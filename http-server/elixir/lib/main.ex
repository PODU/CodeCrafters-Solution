defmodule Main do
  @moduledoc "The escript entry point: `./your_program.sh [--directory <dir>]`."

  @default_port 4221

  def main(args) do
    directory = parse_args(args, nil)
    # PORT is only there so several servers can be tested side by side locally.
    port = System.get_env("PORT", Integer.to_string(@default_port)) |> String.to_integer()

    {:error, reason} = Server.serve(Routes.new(directory), port)
    IO.puts(:stderr, "Server stopped: #{:inet.format_error(reason)}")
    System.halt(1)
  end

  defp parse_args(["--directory", directory | rest], _), do: parse_args(rest, directory)
  defp parse_args([], directory), do: directory

  defp parse_args(_, _) do
    IO.puts(:stderr, "usage: ./your_program.sh [--directory <dir>]")
    System.halt(1)
  end
end
