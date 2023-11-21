# DNS server in C

My take on the [CodeCrafters "Build your own DNS server"](https://app.codecrafters.io/courses/dns-server/overview)
challenge. It's a DNS server on UDP port 2053, written directly on POSIX
sockets. It can forward queries to another DNS server, or answer them itself.
It's a port of my Java solution.

## Running it

You'll need a C23 compiler, CMake, [vcpkg](https://vcpkg.io), and Linux.

```sh
export VCPKG_ROOT=/path/to/vcpkg
./your_program.sh                          # answer every A query with 8.8.8.8
./your_program.sh --resolver 8.8.8.8:53    # forward queries to Google's public DNS
```

Set `PORT` to listen somewhere other than 2053, e.g. to run several copies side by side.

To query it, use `dig`:

```sh
dig @127.0.0.1 -p 2053 github.com
```

## How it fits together

| File | What it does |
| --- | --- |
| `message.c` | Parses and writes DNS messages, including compressed names (see below) |
| `server.c` | Receives queries, builds replies, and handles each request on its own thread |
| `forwarder.c` | Sends one question at a time to the upstream server and waits for the matching reply |
| `main.c` | Reads `--resolver` and starts the server |
| `util.c` | Allocation that can't fail, a growable byte buffer, and Java-style integer parsing |

**`message.c`:** messages follow [RFC 1035](https://www.rfc-editor.org/rfc/rfc1035#section-4.1). A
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
all of them are sent at once, each from its own pthread and socket. The answers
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
- **Threads, not virtual threads:** each request, and each forwarded question, gets a
  real pthread, so a flood of queries costs more than it did in Java.
- **IPv4 only:** the server listens on all IPv4 addresses. The upstream server can be IPv6.
- **ASCII names:** names are handled as single-byte text. Internationalized names
  still work in their `xn--` form.
