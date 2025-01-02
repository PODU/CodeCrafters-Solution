import net from "node:net";
import { ByteReader } from "./byte_reader.js";
import { BadRequest, Request } from "./request.js";
import { Response } from "./response.js";
import { acceptsGzip } from "./routes.js";

/** How long a kept-alive connection may sit idle before we close it. */
const IDLE_TIMEOUT_MILLIS = 30_000;

/**
 * Accepts TCP connections and serves HTTP requests on them. Each connection is
 * its own async loop, so connections are served concurrently on one thread.
 */
export class Server {
  #routes;

  constructor(routes) {
    this.#routes = routes;
  }

  serve(port, onError) {
    // allowHalfOpen: a client that sends its request and then shuts down its
    // side still gets an answer, instead of Node closing our side straight away.
    const server = net.createServer({ allowHalfOpen: true }, (socket) => this.#handleConnection(socket));
    server.on("error", onError);
    // The tester restarts us often, so binding needs SO_REUSEADDR. Node and Bun
    // already set it on listening sockets on Unix.
    server.listen(port, () => console.log(`Listening on port ${port}`));
  }

  async #handleConnection(socket) {
    socket.setTimeout(IDLE_TIMEOUT_MILLIS, () => socket.destroy()); // nothing came in for a while
    const reader = new ByteReader(socket);
    try {
      await this.#serveRequests(socket, reader);
      socket.end(() => socket.destroy());
    } catch {
      // The client went away mid-request or mid-response. Nothing to tell them.
      socket.destroy();
    }
  }

  /** Keeps serving requests on this connection until one of us wants to stop. */
  async #serveRequests(socket, reader) {
    while (true) {
      let request;
      try {
        request = await Request.read(reader);
      } catch (error) {
        if (!(error instanceof BadRequest)) {
          throw error;
        }
        await new Response(error.status).header("Connection", "close").writeTo(socket, true);
        return;
      }
      if (request === null) {
        return; // the client hung up
      }

      const keepAlive = request.keepAlive();
      let response;
      try {
        response = await this.#routes.handle(request);
        if (response.hasBody() && acceptsGzip(request)) {
          response.gzip();
        }
      } catch (error) {
        console.error(`Error handling ${request.method} ${request.target}: ${error.message}`);
        response = new Response(500);
      }
      if (!keepAlive) {
        response.header("Connection", "close");
      } else if (request.version === "HTTP/1.0") {
        response.header("Connection", "keep-alive"); // 1.0 clients need to be told it stays open
      }
      await response.writeTo(socket, request.method !== "HEAD");
      if (!keepAlive) {
        return;
      }
    }
  }
}
