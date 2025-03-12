defmodule Response do
  @moduledoc "An HTTP response, built up and then written out in one go."

  @reasons %{
    200 => "OK",
    201 => "Created",
    400 => "Bad Request",
    403 => "Forbidden",
    404 => "Not Found",
    405 => "Method Not Allowed",
    413 => "Content Too Large",
    431 => "Request Header Fields Too Large",
    500 => "Internal Server Error",
    501 => "Not Implemented",
    505 => "HTTP Version Not Supported"
  }

  # headers is a list of {name, value}, kept in the order they were first set.
  defstruct status: 200, headers: [], body: ""

  def new(status), do: %Response{status: status}

  # text comes from the request: bytes read as ISO-8859-1, then held as UTF-8. Turning
  # it back into Latin-1 sends exactly the bytes the client sent; sending the UTF-8
  # string as-is would turn each non-ASCII byte into two.
  def text(text),
    do: new(200) |> put_body("text/plain", :unicode.characters_to_binary(text, :unicode, :latin1))

  @doc "Sets a header, replacing any earlier value for the same name in place."
  def put_header(%Response{headers: headers} = response, name, value) do
    %{response | headers: List.keystore(headers, name, 0, {name, value})}
  end

  def put_body(response, content_type, content) do
    %{put_header(response, "Content-Type", content_type) | body: content}
  end

  @doc "Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size."
  def gzip(%Response{body: body} = response) do
    %{response | body: :zlib.gzip(body)} |> put_header("Content-Encoding", "gzip")
  end

  def body?(%Response{body: body}), do: body != ""

  @doc "A response to HEAD gets the same headers as GET would, but no body."
  def write(%Response{status: status, headers: headers, body: body}, socket, include_body) do
    head = [
      "HTTP/1.1 #{status} #{Map.get(@reasons, status, "Unknown")}\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      # Content-Length is always sent, even when it's 0. Without it, a client on a
      # kept-alive connection can't tell where this response ends and the next begins.
      "Content-Length: #{byte_size(body)}\r\n",
      "\r\n"
    ]

    :gen_tcp.send(socket, if(include_body, do: [head, body], else: head))
  end
end
