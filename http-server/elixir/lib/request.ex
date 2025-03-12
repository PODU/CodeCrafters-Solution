defmodule Request do
  @moduledoc """
  One parsed HTTP/1.x request. Header names are stored in lower case, since
  they're case-insensitive.

  Lines are read as ISO-8859-1 and held as ordinary (UTF-8) Elixir strings, so
  every byte of the request line and headers maps to exactly one character.
  """

  defstruct [:method, :target, :version, :headers, :body]

  defmodule BadRequest do
    @moduledoc "The request was malformed. status is the error to answer with, usually 400."
    defexception [:status, :message]
  end

  @max_line 8 * 1024
  @max_headers 100
  @max_body 16 * 1024 * 1024
  # Numbers outside these ranges are malformed rather than merely too big.
  @max_content_length 9_223_372_036_854_775_807
  @min_chunk_size -2_147_483_648
  @max_chunk_size 2_147_483_647

  def header(%Request{headers: headers}, name), do: Map.get(headers, String.downcase(name))

  @doc "The path part of the target, without any \"?query\"."
  def path(%Request{target: target}) do
    [path | _] = String.split(target, "?", parts: 2)
    path
  end

  @doc """
  Should the connection stay open after this request? HTTP/1.1 keeps it
  open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
  """
  def keep_alive?(%Request{version: version} = request) do
    tokens = String.downcase(header(request, "connection") || "")

    if version == "HTTP/1.0" do
      String.contains?(tokens, "keep-alive")
    else
      not String.contains?(tokens, "close")
    end
  end

  @doc """
  Reads the next request from the socket, starting with any bytes already in
  buffer. Returns `{:ok, request, rest}` with the bytes left over after it,
  `{:error, status}` if it was malformed, or `:closed` if the client hung up
  between requests, went quiet for timeout milliseconds, or the connection broke.
  """
  def read(socket, buffer, timeout) do
    conn = {socket, timeout}

    case read_request_line(conn, buffer) do
      :eof ->
        :closed

      {request_line, rest} ->
        {method, target, version} = parse_request_line(request_line)
        {headers, rest} = read_headers(conn, rest, %{})
        {body, rest} = read_body(conn, rest, headers)
        request = %Request{method: method, target: target, version: version, headers: headers, body: body}
        {:ok, request, rest}
    end
  rescue
    e in BadRequest -> {:error, e.status}
  catch
    :closed -> :closed
  end

  # Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
  defp read_request_line(conn, buffer) do
    case read_line(conn, buffer) do
      {"", rest} -> read_request_line(conn, rest)
      other -> other
    end
  end

  defp parse_request_line(line) do
    case split_dropping_trailing_empties(line, " ") do
      [method, target, version] when method != "" and target != "" ->
        if version in ["HTTP/1.1", "HTTP/1.0"] do
          {method, target, version}
        else
          raise BadRequest, status: 505, message: "unsupported version #{version}"
        end

      _ ->
        raise BadRequest, status: 400, message: "bad request line: #{line}"
    end
  end

  # "GET / HTTP/1.1 " is still three parts, but "GET  / HTTP/1.1" is four.
  defp split_dropping_trailing_empties(line, separator) do
    line
    |> String.split(separator)
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
  end

  defp read_headers(conn, buffer, headers) do
    case read_line(conn, buffer) do
      :eof ->
        raise BadRequest, status: 400, message: "connection closed in the middle of the headers"

      {"", rest} ->
        {headers, rest}

      _ when map_size(headers) >= @max_headers ->
        raise BadRequest, status: 431, message: "too many headers"

      {line, rest} ->
        read_headers(conn, rest, put_header(headers, line))
    end
  end

  defp put_header(headers, line) do
    case String.split(line, ":", parts: 2) do
      [name, value] when name != "" ->
        name = name |> String.trim() |> String.downcase()
        value = String.trim(value)
        # A repeated header is the same as one header with the values joined by commas.
        Map.update(headers, name, value, &(&1 <> ", " <> value))

      _ ->
        raise BadRequest, status: 400, message: "bad header line: #{line}"
    end
  end

  defp read_body(conn, buffer, headers) do
    case headers do
      %{"transfer-encoding" => transfer_encoding} ->
        if String.downcase(transfer_encoding) == "chunked" do
          read_chunked(conn, buffer, [], 0)
        else
          raise BadRequest, status: 501, message: "unsupported transfer encoding #{transfer_encoding}"
        end

      %{"content-length" => content_length} ->
        length =
          case Integer.parse(content_length) do
            {n, ""} when n in 0..@max_content_length -> n
            _ -> raise BadRequest, status: 400, message: "bad Content-Length: #{content_length}"
          end

        if length > @max_body do
          raise BadRequest, status: 413, message: "body too big"
        end

        case read_bytes(conn, buffer, length) do
          :eof -> raise BadRequest, status: 400, message: "connection closed before the whole body arrived"
          body_and_rest -> body_and_rest
        end

      _ ->
        {"", buffer}
    end
  end

  # Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0.
  defp read_chunked(conn, buffer, body, body_size) do
    case read_line(conn, buffer) do
      :eof ->
        raise BadRequest, status: 400, message: "connection closed in the middle of a chunked body"

      {size_line, rest} ->
        size = parse_chunk_size(size_line)

        cond do
          size < 0 or body_size + size > @max_body ->
            raise BadRequest, status: 413, message: "body too big"

          size == 0 ->
            # Optional trailer headers follow the last chunk, up to a blank line.
            {IO.iodata_to_binary(body), skip_trailers(conn, rest)}

          true ->
            {chunk, rest} =
              case read_bytes(conn, rest, size) do
                :eof -> raise BadRequest, status: 400, message: "connection closed in the middle of a chunk"
                chunk_and_rest -> chunk_and_rest
              end

            # The CRLF after each chunk's data.
            rest =
              case read_line(conn, rest) do
                :eof -> ""
                {_, rest} -> rest
              end

            read_chunked(conn, rest, [body, chunk], body_size + size)
        end
    end
  end

  # Chunk extensions can follow the size, after a ";". They're ignored.
  defp parse_chunk_size(size_line) do
    [hex | _] = String.split(size_line, ";", parts: 2)

    case Integer.parse(String.trim(hex), 16) do
      {size, ""} when size in @min_chunk_size..@max_chunk_size -> size
      _ -> raise BadRequest, status: 400, message: "bad chunk size: #{size_line}"
    end
  end

  defp skip_trailers(conn, buffer) do
    case read_line(conn, buffer) do
      :eof -> ""
      {"", rest} -> rest
      {_trailer, rest} -> skip_trailers(conn, rest)
    end
  end

  # Reads one line, without its line ending. Lines should end in CRLF, but a
  # bare LF is accepted too. Returns :eof at the end of the stream if nothing
  # was read. Only the first @max_line + 1 bytes are searched for the LF, since
  # the buffer may already hold a large part of the body.
  defp read_line(conn, buffer) do
    case :binary.match(buffer, "\n", scope: {0, min(byte_size(buffer), @max_line + 1)}) do
      {pos, _} when pos > @max_line ->
        raise BadRequest, status: 431, message: "line too long"

      {pos, _} ->
        <<line::binary-size(pos), ?\n, rest::binary>> = buffer
        {line |> drop_trailing_cr() |> :unicode.characters_to_binary(:latin1), rest}

      :nomatch when byte_size(buffer) > @max_line ->
        raise BadRequest, status: 431, message: "line too long"

      :nomatch ->
        case recv(conn) do
          {:ok, data} -> read_line(conn, buffer <> data)
          :eof when buffer == "" -> :eof
          :eof -> raise BadRequest, status: 400, message: "connection closed in the middle of a line"
        end
    end
  end

  defp drop_trailing_cr(line) do
    size = byte_size(line) - 1

    case line do
      <<content::binary-size(size), ?\r>> -> content
      _ -> line
    end
  end

  # Returns {exactly n bytes, the rest}, or :eof if the stream ends first.
  defp read_bytes(_conn, buffer, n) when byte_size(buffer) >= n do
    <<data::binary-size(n), rest::binary>> = buffer
    {data, rest}
  end

  defp read_bytes(conn, buffer, n) do
    case recv(conn) do
      {:ok, data} -> read_bytes(conn, buffer <> data, n)
      :eof -> :eof
    end
  end

  # A clean close is :eof, which the parser can turn into a 400 when it comes
  # mid-request. A timeout or a broken connection just drops the connection.
  defp recv({socket, timeout}) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} -> {:ok, data}
      {:error, :closed} -> :eof
      {:error, _} -> throw(:closed)
    end
  end
end
