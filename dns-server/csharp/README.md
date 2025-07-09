# DNS server in C#

My take on the [CodeCrafters "Build your own DNS server"](https://app.codecrafters.io/courses/dns-server/overview)
challenge. It's a DNS server on UDP port 2053. It can forward queries to another
DNS server, or answer them itself.

It's a port of my Java solution, with the same behavior. It needs no NuGet
packages: sockets are `System.Net.Sockets`.

## Running it

You'll need .NET 10.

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
| `Message.cs` | Parses and writes DNS messages, including compressed names (see below) |
| `Server.cs` | Receives queries, builds replies, and handles each request on its own task |
| `Forwarder.cs` | Sends one question at a time to the upstream server and waits for the matching reply |
| `Program.cs` | Reads `--resolver` and starts the server |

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

**Forwarding:** the upstream server used in the tests only answers messages with
a single question. So each question goes in its own query, with a fresh ID, and
all of them are sent at once. The answers are put back in question order. The
server waits for an upstream reply for up to 1 second, since clients usually
give up after 2. The waiting is done with `async`/`await`, where the Java
version blocks a virtual thread, so a slow upstream doesn't tie up a thread.

**When there's no answer:** if there's no upstream server, the server answers
every A question with `8.8.8.8` itself. The course's earlier stages require
this. When forwarding, it passes on what the upstream server said instead: its
answers, its `RA` flag, and its response code (the first non-zero one when the
questions were split up). An upstream that never replies gets "server failure"
(`RCODE` 2).

## Limits

- **UDP only:** no TCP, so it can't handle replies too big for one UDP packet.
- **No cache:** upstream answers aren't cached.
- **No pass-through:** upstream authority and additional records aren't passed on.
- **ASCII names:** names are handled as single-byte text. Internationalized names
  still work in their `xn--` form.
