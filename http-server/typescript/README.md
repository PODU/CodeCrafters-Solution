# HTTP server in TypeScript

My take on the [CodeCrafters "Build your own HTTP server"](https://app.codecrafters.io/courses/http-server/overview)
challenge. It's an HTTP/1.1 server written directly on TCP sockets (`node:net`), with
no HTTP library. It covers the base course and both extensions, compression and
persistent connections. It's a port of my Java solution.

## Running it

You'll need [Bun](https://bun.sh) 1.3. There are no runtime dependencies: sockets
are `node:net` and gzip is `node:zlib`.

```sh
./your_program.sh --directory /tmp/files
curl -i http://localhost:4221/echo/hello
curl -i -H "Accept-Encoding: gzip" http://localhost:4221/echo/hello --output -
curl -i --data "12345" http://localhost:4221/files/number
curl -i http://localhost:4221/files/number
```

Set `PORT` to listen somewhere other than 4221, e.g. to run several copies at once.

To type-check, run `bun install` once (for `@types/bun`), then `bunx -p typescript tsc --noEmit`.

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
| `app/main.ts` | Reads `--directory` and starts the server |
| `app/server.ts` | Accepts connections and serves each one in its own async loop (see below) |
| `app/byte_reader.ts` | Turns a socket's `data` events into lines and byte counts that can be awaited |
| `app/request.ts` | Parses the request line, headers and body (see below) |
| `app/response.ts` | Writes the status line, headers and body, and can gzip the body (see below) |
| `app/routes.ts` | The endpoints, and the checks that keep file paths inside `--directory` (see below) |

**`server.ts`:** each connection can carry several requests in a row. HTTP/1.1
connections stay open until the client sends `Connection: close`, and HTTP/1.0
ones close unless the client sends `keep-alive`. When a connection is about to
close, the response says so with `Connection: close`. An open connection is
dropped after 30 idle seconds. Connections run concurrently on the event loop;
each one awaits its own reads, so a slow client never blocks the others.

**`request.ts`:** the body is read using either `Content-Length` or chunked
transfer encoding. Malformed requests get a `400` response, and the connection
closes. There are also size limits:

| Limit | Response if exceeded |
| --- | --- |
| A line over 8KB | `431` |
| More than 100 headers | `431` |
| A body over 16MB | `413` |

**`response.ts`:** `Content-Length` is sent on every response, even when it's 0.
Without it, a client on a persistent connection couldn't tell where one
response ends and the next begins. If the client's `Accept-Encoding` lists
`gzip` (`;q=0` counts as a refusal), the body is gzipped and
`Content-Encoding: gzip` is set.

**`routes.ts`:** file names are percent-decoded and then normalized. A name that
would end up outside `--directory`, like `../../etc/passwd`, gets `404` on
`GET` and `403` on `POST`.

## Limits

- **No pipelining in parallel:** requests on one connection are answered in order, one at a time. That's correct HTTP, just not parallel.
- **No HTTPS or HTTP/2.**
- **Bodies in memory:** request and response bodies are held in memory in full, which is why bodies are capped at 16MB.
- **No content types:** files are always sent as `application/octet-stream`.
