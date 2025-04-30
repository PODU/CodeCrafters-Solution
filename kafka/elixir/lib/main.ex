defmodule Broker do
  @moduledoc """
  Listens for clients and answers their requests. Each connection gets its own
  process, and requests on one connection are answered in order.
  """

  use Application

  import WireWriter, only: [int32: 1, empty_tagged_fields: 0]

  @port 9092
  @default_log_directory "/tmp/kraft-combined-logs"

  @api_produce 0
  @api_fetch 1
  @api_versions 18
  @api_describe_topic_partitions 75

  def default_log_directory, do: @default_log_directory

  def start(_type, _args) do
    log_directory = Application.get_env(:codecrafters_kafka, :log_directory, @default_log_directory)

    children = [
      {Task.Supervisor, name: Broker.ConnectionSupervisor},
      Produce.AppendLock,
      Supervisor.child_spec({Task, fn -> listen(log_directory) end}, restart: :permanent)
    ]

    Supervisor.start_link(children, strategy: :one_for_one)
  end

  def listen(log_directory) do
    # The tester restarts us often, so reuseaddr keeps us from tripping over the old socket.
    # {:packet, 4} makes the VM handle Kafka's framing: every message is preceded by its
    # size as a 4-byte big-endian integer, in both directions.
    {:ok, socket} =
      :gen_tcp.listen(@port, [:binary, packet: 4, active: false, reuseaddr: true])

    accept(socket, log_directory)
  end

  defp accept(socket, log_directory) do
    {:ok, client} = :gen_tcp.accept(socket)

    {:ok, pid} =
      Task.Supervisor.start_child(Broker.ConnectionSupervisor, fn -> serve(client, log_directory) end)

    # Hand the socket over so it closes when its connection's process ends. If the client has
    # already gone and the socket is closed, there's nothing to hand over, which is fine.
    _ = :gen_tcp.controlling_process(client, pid)
    accept(socket, log_directory)
  end

  defp serve(client, log_directory) do
    case :gen_tcp.recv(client, 0) do
      {:ok, message} ->
        case handle(message, log_directory) do
          {:ok, response} ->
            case :gen_tcp.send(client, response) do
              :ok -> serve(client, log_directory)
              {:error, _reason} -> :gen_tcp.close(client)
            end

          {:error, reason} ->
            IO.puts(:stderr, "Dropping a connection: #{reason}")
            :gen_tcp.close(client)
        end

      # The client hung up between requests, which is how connections normally end.
      {:error, :closed} ->
        :ok

      {:error, reason} ->
        IO.puts(:stderr, "Dropping a connection: #{inspect(reason)}")
        :gen_tcp.close(client)
    end
  end

  defp handle(message, log_directory) do
    respond(parse_header(message), log_directory)
  rescue
    exception -> {:error, Exception.message(exception)}
  end

  # Every request starts with this header (version 2), then the API's own body.
  defp parse_header(message) do
    {api_key, rest} = WireReader.int16(message)
    {api_version, rest} = WireReader.int16(rest)
    {correlation_id, rest} = WireReader.int32(rest)
    {client_id, rest} = WireReader.nullable_string(rest)

    %{
      api_key: api_key,
      api_version: api_version,
      correlation_id: correlation_id,
      client_id: client_id,
      body: WireReader.skip_tagged_fields(rest)
    }
  end

  # The response without its size prefix: the response header, then the body.
  defp respond(%{api_key: api_key, correlation_id: correlation_id} = request, log_directory) do
    case api_key do
      # ApiVersions always uses the old response header with no tagged fields, so
      # that even a client that doesn't know which versions we speak can read it.
      @api_versions ->
        {:ok, [int32(correlation_id), ApiVersions.respond(request)]}

      @api_describe_topic_partitions ->
        metadata = ClusterMetadata.load(log_directory)

        {:ok,
         [int32(correlation_id), empty_tagged_fields(), DescribeTopicPartitions.respond(request, metadata)]}

      @api_fetch ->
        metadata = ClusterMetadata.load(log_directory)
        {:ok, [int32(correlation_id), empty_tagged_fields(), Fetch.respond(request, metadata, log_directory)]}

      @api_produce ->
        metadata = ClusterMetadata.load(log_directory)
        {:ok, [int32(correlation_id), empty_tagged_fields(), Produce.respond(request, metadata, log_directory)]}

      other ->
        {:error, "unsupported API key #{other}"}
    end
  end
end

defmodule CLI do
  def main(args) do
    log_directory =
      case args do
        [properties_file | _] -> log_directory_from(properties_file)
        [] -> Broker.default_log_directory()
      end

    # The broker application reads this when it starts.
    Application.put_env(:codecrafters_kafka, :log_directory, log_directory, persistent: true)

    {:ok, _pid} = Application.ensure_all_started(:codecrafters_kafka)
    Process.sleep(:infinity)
  end

  @doc "Takes log.dirs from server.properties, the same place a real broker looks."
  def log_directory_from(properties_file) do
    directories =
      case File.read(properties_file) do
        {:ok, contents} ->
          contents
          |> String.split(["\r\n", "\n"])
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == "" or String.starts_with?(&1, ["#", "!"])))
          |> Enum.map(&String.split(&1, ["=", ":"], parts: 2))
          |> Enum.reduce(Broker.default_log_directory(), fn
            [key, value], directories ->
              if String.trim(key) == "log.dirs", do: String.trim(value), else: directories

            _line, directories ->
              directories
          end)

        {:error, _reason} ->
          Broker.default_log_directory()
      end

    # log.dirs can list several directories. We only ever use the first.
    directories |> String.split(",") |> hd() |> String.trim()
  end
end
