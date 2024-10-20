# DNS server in C++

My take on the [CodeCrafters "Build your own DNS server"](https://app.codecrafters.io/courses/dns-server/overview)
challenge, ported from my Java solution. It's a DNS server on UDP port 2053. It
can forward queries to another DNS server, or answer them itself.

## Running it

You'll need a C++23 compiler, CMake, and [vcpkg](https://vcpkg.io) (with
`VCPKG_ROOT` set). There are no libraries beyond the standard one. It runs on
Linux and macOS: the sockets are POSIX.

```sh
./your_program.sh                          # answer every A query with 8.8.8.8
./your_program.sh --resolver 8.8.8.8:53    # forward queries to Google's public DNS
```

To query it, use `dig`:

```sh
dig @127.0.0.1 -p 2053 github.com
```

Setting `PORT` makes it listen on another port, for running several servers side by side.

## How it fits together

| File | What it does |
| --- | --- |
| `message` | Parses and writes DNS messages, including compressed names (see below) |
| `server` | Receives queries, builds replies, and handles each request on its own thread |
| `forwarder` | Sends one question at a time to the upstream server and waits for the matching reply |
| `main.cpp` | Reads `--resolver` and starts the server |
| `udp_socket.hpp` | A UDP socket that closes itself, and the receive timeout |

Each module is a `.hpp` with its `.cpp` under `src/`.

**`message`:** messages follow [RFC 1035](https://www.rfc-editor.org/rfc/rfc1035#section-4.1). A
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

**Forwarding:** the upstream server used in the tests only answers messages with
a single question. So each question goes in its own query, with a fresh ID, and
all of them are sent at once from their own threads (`std::async`). The answers
are put back in question order. The server waits for an upstream reply for up
to 1 second, since clients usually give up after 2.

**When there's no answer:** if there's no upstream server, or it has no answer
for an A question, the server answers with `8.8.8.8` itself. The course's
earlier stages require this, but a real DNS server would return an empty
answer or `NXDOMAIN` instead.

## Limits

- **UDP only:** no TCP, so it can't handle replies too big for one UDP packet.
- **No cache:** upstream answers aren't cached.
- **No pass-through:** upstream error codes and authority records aren't passed on.
- **ASCII names:** names are handled as single-byte text. Internationalized names
  still work in their `xn--` form.
- **Threads, not virtual threads:** each request and each question gets an OS
  thread. Fine for the tester, but a flood of queries means a flood of threads.
- **IPv4 only:** the server listens on `0.0.0.0`.
