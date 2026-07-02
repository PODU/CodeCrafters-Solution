import { createServer, type Socket } from "node:net";
import { ByteReader } from "./byte_reader.ts";
import { BadRequest, Request } from "./request.ts";
import { Response } from "./response.ts";
import { acceptsGzip, type Routes } from "./routes.ts";

const IDLE_TIMEOUT_MS = 30_000;

export class Server {
  constructor(private readonly routes: Routes) {}

  // Only settles (rejects) if the listener errors.
  serve(port: number): Promise<never> {
    return new Promise((_, reject) => {
      // A client may half-close right after sending its request and still expect
      // a response, so we decide when our side closes.
      const server = createServer({ allowHalfOpen: true }, (socket) => {
        void this.handleConnection(socket);
      });
      server.on("error", reject);
      // No SO_REUSEADDR option needed: Node and Bun already set it on listening
      // sockets on Linux/macOS, which matters since the tester restarts us often.
      server.listen(port, () => {
        console.log(`Listening on port ${port}`);
      });
    });
  }

  private async handleConnection(socket: Socket): Promise<void> {
    socket.setTimeout(IDLE_TIMEOUT_MS, () => socket.destroy());
    const reader = new ByteReader(socket);
    try {
      while (true) {
        let request: Request | null;
        try {
          request = await Request.read(reader);
        } catch (error) {
          if (!(error instanceof BadRequest)) {
            throw error;
          }
          new Response(error.status).header("Connection", "close").writeTo(socket, true);
          return;
        }
        if (request === null) {
          return;
        }

        const keepAlive = request.keepAlive();
        let response: Response;
        try {
          response = await this.routes.handle(request);
          if (response.hasBody() && acceptsGzip(request)) {
            response.gzip();
          }
        } catch (error) {
          const message = error instanceof Error ? error.message : String(error);
          console.error(`Error handling ${request.method} ${request.target}: ${message}`);
          response = new Response(500);
        }
        if (!keepAlive) {
          response.header("Connection", "close");
        } else if (request.version === "HTTP/1.0") {
          response.header("Connection", "keep-alive"); // 1.0 needs it spelled out
        }
        response.writeTo(socket, request.method !== "HEAD");
        if (!keepAlive) {
          return;
        }
      }
    } catch {
      // client went away mid-exchange
    } finally {
      socket.end();
    }
  }
}
