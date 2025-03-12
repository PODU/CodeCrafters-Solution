defmodule Server do
  @moduledoc "Accepts TCP connections and serves HTTP requests on them, one process per connection."

  # How long a kept-alive connection may sit idle before we close it.
  @idle_timeout 30_000

  @doc "Listens on the port and serves forever. Only returns if listening or accepting fails."
  def serve(routes, port) do
    # The tester restarts the program often. Without reuseaddr, binding can fail
    # while the previous run's sockets are still winding down. The socket is
    # passive and raw: we pull bytes with recv and parse HTTP ourselves.
    case :gen_tcp.listen(port, [:binary, packet: :raw, active: false, reuseaddr: true]) do
      {:ok, listen_socket} ->
        IO.puts("Listening on port #{port}")
        accept_loop(listen_socket, routes)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp accept_loop(listen_socket, routes) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, socket} ->
        start_connection(socket, routes)
        accept_loop(listen_socket, routes)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The accepting process owns the new socket, so the connection's process waits
  # until ownership has been handed over before touching it.
  defp start_connection(socket, routes) do
    pid =
      spawn(fn ->
        receive do
          :go -> handle_connection(socket, routes)
        end
      end)

    case :gen_tcp.controlling_process(socket, pid) do
      :ok ->
        send(pid, :go)

      {:error, _} ->
        # The client hung up before we got going.
        Process.exit(pid, :kill)
        :gen_tcp.close(socket)
    end
  end

  defp handle_connection(socket, routes) do
    serve_requests(socket, "", routes)
    :gen_tcp.close(socket)
  end

  # Keeps serving requests on this connection until one of us wants to stop.
  # buffer holds bytes already received that belong to the next request.
  defp serve_requests(socket, buffer, routes) do
    case Request.read(socket, buffer, @idle_timeout) do
      :closed ->
        # The client hung up, went quiet for too long, or the connection broke.
        # Nothing to tell them.
        :ok

      {:error, status} ->
        Response.new(status)
        |> Response.put_header("Connection", "close")
        |> Response.write(socket, true)

      {:ok, request, rest} ->
        keep_alive = Request.keep_alive?(request)

        response =
          request
          |> respond(routes)
          |> connection_header(request, keep_alive)

        case Response.write(response, socket, request.method != "HEAD") do
          :ok when keep_alive -> serve_requests(socket, rest, routes)
          _ -> :ok
        end
    end
  end

  defp respond(request, routes) do
    response = Routes.handle(routes, request)

    if Response.body?(response) and Routes.accepts_gzip?(request) do
      Response.gzip(response)
    else
      response
    end
  rescue
    e in File.Error ->
      IO.puts(:stderr, "Error handling #{request.method} #{request.target}: #{Exception.message(e)}")
      Response.new(500)
  end

  defp connection_header(response, _request, false),
    do: Response.put_header(response, "Connection", "close")

  # 1.0 clients need to be told the connection stays open.
  defp connection_header(response, %Request{version: "HTTP/1.0"}, true),
    do: Response.put_header(response, "Connection", "keep-alive")

  defp connection_header(response, _request, true), do: response
end
