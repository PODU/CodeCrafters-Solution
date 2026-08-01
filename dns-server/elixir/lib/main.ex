defmodule Main do
  @moduledoc "The escript entry point: `./your_program.sh [--resolver <ip>:<port>]`."

  @default_port 2053

  def main(args) do
    upstream = parse_args(args, nil)
    # PORT is only there so several servers can be tested side by side locally.
    port = System.get_env("PORT", Integer.to_string(@default_port)) |> String.to_integer()

    {:error, reason} = Server.serve(upstream, port)
    IO.puts(:stderr, "Server stopped: #{:inet.format_error(reason)}")
    System.halt(1)
  end

  defp parse_args(["--resolver", address | rest], _), do: parse_args(rest, parse_address(address))
  defp parse_args([], upstream), do: upstream

  defp parse_args(_, _) do
    IO.puts(:stderr, "usage: ./your_program.sh [--resolver <ip>:<port>]")
    System.halt(1)
  end

  # "1.2.3.4:53". The port is split off at the last colon. The host is kept as
  # a charlist, which :gen_udp takes as either an IP address or a host name.
  defp parse_address(address) do
    case String.split(address, ":") do
      [host] ->
        {String.to_charlist(host), 53}

      parts ->
        {host_parts, [port]} = Enum.split(parts, -1)
        {host_parts |> Enum.join(":") |> String.to_charlist(), parse_port(port)}
    end
  end

  defp parse_port(text) do
    port = String.to_integer(text)

    if port in 0..65535 do
      port
    else
      raise ArgumentError, "port out of range: #{port}"
    end
  end
end
