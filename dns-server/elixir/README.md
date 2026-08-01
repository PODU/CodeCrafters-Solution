# DNS server in Elixir

My take on the [CodeCrafters "Build your own DNS server"](https://app.codecrafters.io/courses/dns-server/overview)
challenge, ported from my Java solution. It's a DNS server on UDP port 2053,
written with `:gen_udp` and binary pattern matching. It can forward queries to
another DNS server, or answer them itself.

## Running it

You'll need Elixir 1.18 or later (CodeCrafters runs 1.19).

```sh
./your_program.sh                          # answer every A query with 8.8.8.8
./your_program.sh --resolver 8.8.8.8:53    # forward queries to Google's public DNS
```

To query it, use `dig`:

```sh
dig @127.0.0.1 -p 2053 github.com
```

Set `PORT` to listen somewhere other than 2053, e.g. to run several servers side by side.

## How it fits together

| File | What it does |
| --- | --- |
| `lib/message.ex` | Parses and writes DNS messages, including compressed names (see below) |
| `lib/server.ex` | Receives queries, builds replies, and handles each request in its own process |
| `lib/forwarder.ex` | Sends one question at a time to the upstream server and waits for the matching reply |
| `lib/main.ex` | The escript entry point: reads `--resolver` and starts the server |

**`Message`:** messages follow [RFC 1035](https://www.rfc-editor.org/rfc/rfc1035#section-4.1). A
name in a query can end in a compression pointer, which says the rest of the name
appears earlier in the message. The parser follows these pointers, and gives up
if they go round in a loop. Replies are written without compression.

**The reply copies these fields from the query:**
- the ID
- the opcode
- the "recursion desired" flag
- the questions

Only standard queries (opcode 0) are answered. Any other opcode gets
"not implemented" (`RCODE` 4), and a message that can't be parsed gets "format
error" (`RCODE` 1).

**`Server`:** one process reads datagrams off the socket, and each request gets
a lightweight BEAM process of its own. That process sends the reply on the same
socket, so a slow upstream doesn't hold up other clients.

**Forwarding:** the upstream server used in the tests only answers messages with
a single question. So each question goes in its own query, with a fresh ID, and
all of them are sent at once from their own `Task`s. The answers are put back in
question order. The server waits for an upstream reply for up to 1 second, since
clients usually give up after 2.

**When there's no answer:** if there's no upstream server, or it has no answer
for an A question, the server answers with `8.8.8.8` itself. The course's
earlier stages require this, but a real DNS server would return an empty
answer or `NXDOMAIN` instead.

## Limits

- **UDP only:** no TCP, so it can't handle replies too big for one UDP packet.
- **IPv4 only:** the server listens, and talks to the upstream server, over IPv4.
- **No cache:** upstream answers aren't cached.
- **No pass-through:** upstream error codes and authority records aren't passed on.
- **ASCII names:** names are handled as single-byte text. Internationalized names
  still work in their `xn--` form.
