# HTTP server in PHP

My take on the [CodeCrafters "Build your own HTTP server"](https://app.codecrafters.io/courses/http-server/overview)
challenge. It's an HTTP/1.1 server written directly on TCP sockets, with no HTTP
library. It covers the base course and both extensions, compression and
persistent connections. It's a port of my Java solution.

## Running it

You'll need PHP 8.1 or newer, with the zlib extension (most builds include it).

```sh
./your_program.sh --directory /tmp/files
curl -i http://localhost:4221/echo/hello
curl -i -H "Accept-Encoding: gzip" http://localhost:4221/echo/hello --output -
curl -i --data "12345" http://localhost:4221/files/number
curl -i http://localhost:4221/files/number
```

Set `PORT` to listen somewhere other than 4221, for example to run several servers side by side.

| Endpoint | What it does |
| --- | --- |
| `GET /` | Returns `200`, with an empty body |
| `GET /echo/{text}` | Returns the text, as `text/plain` |
| `GET /user-agent` | Returns the request's `User-Agent` header |
| `GET /files/{name}` | Returns a file from `--directory`, or `404` |
| `POST /files/{name}` | Saves the request body as that file and returns `201` |

`HEAD` works wherever `GET` does. A known path with the wrong method gets
`405`, with an `Allow` header listing the methods it accepts.

## How it fits together

| File | What it does |
| --- | --- |
| `app/main.php` | Reads `--directory`, turns PHP warnings into exceptions, and starts the server |
| `app/Server.php` | Accepts connections and serves all of them from one `stream_select()` loop (see below) |
| `app/Request.php` | Parses the request line, headers and body (see below) |
| `app/Response.php` | Builds the status line, headers and body, and can gzip the body (see below) |
| `app/Routes.php` | The endpoints, and the checks that keep file paths inside `--directory` (see below) |

**`Server`:** each connection can carry several requests in a row. HTTP/1.1
connections stay open until the client sends `Connection: close`, and HTTP/1.0
ones close unless the client sends `keep-alive`. When a connection is about to
close, the response says so with `Connection: close`. An open connection is
dropped after 30 idle seconds. Sockets are non-blocking, and each connection
has its own input and output buffers, so one slow client doesn't hold up the others.

**`Request`:** the body is read using either `Content-Length` or chunked
transfer encoding. Since data arrives in pieces, the parser runs on whatever
has been buffered so far and asks for more if the request isn't complete yet.
Malformed requests get a `400` response, and the connection closes. There are
also size limits:

| Limit | Response if exceeded |
| --- | --- |
| A line over 8KB | `431` |
| More than 100 headers | `431` |
| A body over 16MB | `413` |

**`Response`:** `Content-Length` is sent on every response, even when it's 0.
Without it, a client on a persistent connection couldn't tell where one
response ends and the next begins. If the client's `Accept-Encoding` lists
`gzip` (`;q=0` counts as a refusal), the body is gzipped with `gzencode` and
`Content-Encoding: gzip` is set.

**`Routes`:** file names are percent-decoded and then normalized. A name that
would end up outside `--directory`, like `../../etc/passwd`, gets `404` on
`GET` and `403` on `POST`.

## Limits

- **One process, one event loop:** PHP has no threads, so the Java version's thread per connection became a `stream_select()` loop. I picked it over `pcntl_fork()` per connection because `pcntl` isn't compiled into every PHP build (the official Docker images leave it out, and Windows has none), and the loop needs nothing extra. The cost is that file reads, writes and gzip block the loop while they run, so one big file briefly stalls every other connection.
- **No pipelining in parallel:** requests on one connection are answered in order, one at a time. That's correct HTTP, just not parallel.
- **No HTTPS or HTTP/2.**
- **Bodies in memory:** request and response bodies are held in memory in full, which is why bodies are capped at 16MB.
- **No content types:** files are always sent as `application/octet-stream`.
- **Unix paths:** file paths are handled as `/`-separated, which is what CodeCrafters runs on.
