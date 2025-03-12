defmodule Routes do
  @moduledoc """
  The endpoints:

      GET  /                  200, empty
      GET  /echo/{text}       the text back, as text/plain
      GET  /user-agent        the User-Agent header back
      GET  /files/{name}      a file from the --directory
      POST /files/{name}      saves the body as a file in the --directory

  HEAD works wherever GET does.
  """

  # directory is nil when --directory wasn't given.
  defstruct [:directory]

  def new(nil), do: %Routes{}
  def new(directory), do: %Routes{directory: directory |> Path.absname() |> Path.expand()}

  @doc "Answers the request. File errors other than a missing file raise File.Error."
  def handle(%Routes{directory: directory}, %Request{} = request) do
    method = if request.method == "HEAD", do: "GET", else: request.method
    route(Request.path(request), method, request, directory)
  end

  defp route("/", "GET", _request, _directory), do: Response.new(200)
  defp route("/", _method, _request, _directory), do: not_allowed("GET, HEAD")

  defp route("/echo/" <> text, "GET", _request, _directory), do: Response.text(text)
  defp route("/echo/" <> _, _method, _request, _directory), do: not_allowed("GET, HEAD")

  defp route("/user-agent", "GET", request, _directory),
    do: Response.text(Request.header(request, "User-Agent") || "")

  defp route("/user-agent", _method, _request, _directory), do: not_allowed("GET, HEAD")

  defp route("/files/" <> name, method, request, directory) when directory != nil do
    case method do
      "GET" -> read_file(directory, name)
      "POST" -> write_file(directory, name, request.body)
      _ -> not_allowed("GET, HEAD, POST")
    end
  end

  defp route(_path, _method, _request, _directory), do: Response.new(404)

  defp read_file(directory, name) do
    file = resolve(directory, name)

    if file == nil or not File.regular?(file) do
      Response.new(404)
    else
      case File.read(file) do
        {:ok, content} -> Response.new(200) |> Response.put_body("application/octet-stream", content)
        {:error, :enoent} -> Response.new(404)
        {:error, reason} -> raise File.Error, reason: reason, action: "read file", path: file
      end
    end
  end

  defp write_file(directory, name, content) do
    file = resolve(directory, name)

    if file == nil or File.dir?(file) do
      Response.new(403)
    else
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, content)
      Response.new(201)
    end
  end

  # Maps a name from the URL to a file in the directory. Returns nil for names
  # that would escape it, like "../../etc/passwd". An absolute name is taken as
  # is, and is only allowed if it happens to point inside the directory.
  defp resolve(directory, name) do
    decoded = percent_decode(name)

    if decoded == nil or decoded == "" or String.contains?(decoded, <<0>>) do
      nil
    else
      # absname leaves an absolute name alone and puts a relative one under the
      # directory, and expand then folds away "." and ".." without touching the disk.
      file = decoded |> Path.absname(directory) |> Path.expand()
      if strictly_inside?(file, directory), do: file, else: nil
    end
  end

  defp strictly_inside?(file, directory) do
    file_parts = Path.split(file)
    directory_parts = Path.split(directory)

    length(file_parts) > length(directory_parts) and
      Enum.take(file_parts, length(directory_parts)) == directory_parts
  end

  # Turns %2F and friends back into characters. Returns nil if an escape is
  # broken. The decoded bytes are read as UTF-8, with bad sequences replaced.
  # Names without escapes go through this too, or a raw "é" would become "Ã©".
  defp percent_decode(text), do: decode_escapes(text, [])

  defguardp is_hex(c) when c in ?0..?9 or c in ?a..?f or c in ?A..?F

  defp decode_escapes("", bytes),
    do: bytes |> Enum.reverse() |> :erlang.list_to_binary() |> String.replace_invalid()

  defp decode_escapes(<<?%, high, low, rest::binary>>, bytes) when is_hex(high) and is_hex(low),
    do: decode_escapes(rest, [hex_value(high) * 16 + hex_value(low) | bytes])

  defp decode_escapes(<<?%, _::binary>>, _bytes), do: nil

  # Each character came from one byte of the request, so it fits back in one.
  defp decode_escapes(<<c::utf8, rest::binary>>, bytes), do: decode_escapes(rest, [c | bytes])

  defp hex_value(c) when c in ?0..?9, do: c - ?0
  defp hex_value(c) when c in ?a..?f, do: c - ?a + 10
  defp hex_value(c) when c in ?A..?F, do: c - ?A + 10

  defp not_allowed(allowed), do: Response.new(405) |> Response.put_header("Allow", allowed)

  @doc """
  Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
  A q of 0 means "not this one".
  """
  def accepts_gzip?(request) do
    case Request.header(request, "Accept-Encoding") do
      nil ->
        false

      accepted ->
        gzip =
          accepted
          |> String.split(",")
          |> Enum.map(&String.split(&1, ";"))
          |> Enum.find(fn [coding | _] -> String.downcase(String.trim(coding)) == "gzip" end)

        case gzip do
          nil -> false
          [_coding | parameters] -> positive_q?(parameters)
        end
    end
  end

  defp positive_q?(parameters) do
    q =
      parameters
      |> Enum.map(&String.downcase(String.trim(&1)))
      |> Enum.find(&String.starts_with?(&1, "q="))

    case q do
      nil ->
        true

      "q=" <> value ->
        case Float.parse(String.trim(value)) do
          {number, ""} -> number > 0
          _ -> false
        end
    end
  end
end
