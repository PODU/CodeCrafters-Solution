# DNS server in Scala

My take on the [CodeCrafters "Build your own DNS server"](https://app.codecrafters.io/courses/dns-server/overview)
challenge. It's a DNS server on UDP port 2053. It can forward queries to another
DNS server, or answer them itself. It's a port of my Java solution.

## Running it

You'll need [scala-cli](https://scala-cli.virtuslab.org/) (it fetches Scala 3.9) and Java 17 or later.

```sh
./your_program.sh                          # answer every A query with 8.8.8.8
./your_program.sh --resolver 8.8.8.8:53    # forward queries to Google's public DNS
```

To query it, use `dig`:

```sh
dig @127.0.0.1 -p 2053 github.com
```

Set `PORT` to listen somewhere other than 2053, e.g. `PORT=5300 ./your_program.sh`.

## How it fits together

All the code is in `src/main/scala/codecrafters_dns_server/`.

| File | What it does |
| --- | --- |
| `Message.scala` | Parses and writes DNS messages, including compressed names (see below) |
| `Server.scala` | Receives queries, builds replies, and handles each request on its own thread |
| `Forwarder.scala` | Sends one question at a time to the upstream server and waits for the matching reply |
| `Main.scala` | Reads `--resolver` and starts the server |

**`Message.scala`:** messages follow [RFC 1035](https://www.rfc-editor.org/rfc/rfc1035#section-4.1). A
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

**`Server.scala`:** requests, and the questions inside them, run on a cached
thread pool. It grows as needed, so a request waiting on its questions never
starves them of a thread. The threads are plain platform ones rather than
virtual ones, so the build doesn't depend on Java 21.

**Forwarding:** the upstream server used in the tests only answers messages with
a single question. So each question goes in its own query, with a fresh ID, and
all of them are sent at once. The answers are put back in question order. The
server waits for an upstream reply for up to 1 second, since clients usually
give up after 2.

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
- **Not an official track:** CodeCrafters has no Scala starter for this course, so
  the build scripts follow its Scala starter for the HTTP server course.
