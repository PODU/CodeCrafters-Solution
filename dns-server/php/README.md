# DNS server in PHP

My take on the [CodeCrafters "Build your own DNS server"](https://app.codecrafters.io/courses/dns-server/overview)
challenge. It's a DNS server on UDP port 2053. It can forward queries to another
DNS server, or answer them itself. It's a port of my Java solution.

## Running it

You'll need PHP 8.1 or newer, with the sockets extension (CodeCrafters' PHP has it).

```sh
./your_program.sh                          # answer every A query with 8.8.8.8
./your_program.sh --resolver 8.8.8.8:53    # forward queries to Google's public DNS
```

Set `PORT` to listen somewhere other than 2053, for example to run several servers side by side.

To query it, use `dig`:

```sh
dig @127.0.0.1 -p 2053 github.com
```

## How it fits together

| File | What it does |
| --- | --- |
| `app/Message.php` | Parses and writes DNS messages, including compressed names (see below) |
| `app/Server.php` | Receives queries, builds replies, and runs every request from one `socket_select()` loop |
| `app/Forwarder.php` | Sends one question at a time to the upstream server and picks out the matching reply |
| `app/main.php` | Reads `--resolver` and starts the server |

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
give up after 2.

**`Server`:** while a request waits on the upstream server, it's parked, and
the loop goes on answering other clients. The loop watches the listening socket
and every upstream query's socket at once, and wakes up when a packet arrives
or the next upstream query runs out of time.

**When there's no answer:** if there's no upstream server, or it has no answer
for an A question, the server answers with `8.8.8.8` itself. The course's
earlier stages require this, but a real DNS server would return an empty
answer or `NXDOMAIN` instead.

## Limits

- **One process, one event loop:** PHP has no threads, so the Java version's virtual thread per request became a `socket_select()` loop. Waiting on upstream doesn't hold anyone up, since it's just another socket in the loop. Only the work between packets runs one request at a time, and for DNS messages that's tiny.
- **UDP only:** no TCP, so it can't handle replies too big for one UDP packet.
- **No cache:** upstream answers aren't cached.
- **No pass-through:** upstream error codes and authority records aren't passed on.
- **ASCII names:** names are handled as single-byte text. Internationalized names
  still work in their `xn--` form.
