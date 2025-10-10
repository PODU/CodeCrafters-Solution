// Listens for clients and answers their requests. The event loop serves
// every connection at once, and requests on one connection are answered in order.
import net from "node:net";
import { WireReader, WireWriter } from "./wire.ts";
import { ApiKey, type Request } from "./request.ts";
import { ClusterMetadata } from "./cluster_metadata.ts";
import * as ApiVersions from "./api_versions.ts";
import * as DescribeTopicPartitions from "./describe_topic_partitions.ts";
import * as Fetch from "./fetch.ts";
import * as Produce from "./produce.ts";

export class Broker {
  readonly port: number;
  readonly logDirectory: string;

  constructor(port: number, logDirectory: string) {
    this.port = port;
    this.logDirectory = logDirectory;
  }

  run(): net.Server {
    const server = net.createServer((socket) => this.#serve(socket));
    // Listening sockets get SO_REUSEADDR, so a quick restart doesn't trip over the old one.
    server.listen(this.port);
    return server;
  }

  #serve(socket: net.Socket): void {
    socket.setNoDelay(true);
    let pending: Buffer = Buffer.alloc(0);
    socket.on("data", (chunk: Buffer) => {
      pending = pending.length === 0 ? chunk : Buffer.concat([pending, chunk]);
      // A chunk can hold part of a request, or several requests back to back.
      while (pending.length >= 4) {
        const size = pending.readInt32BE(0);
        if (size < 0) {
          socket.destroy();
          return;
        }
        if (pending.length < 4 + size) break;
        const message = pending.subarray(4, 4 + size);
        pending = pending.subarray(4 + size);
        try {
          const response = this.#respond(parseHeader(message));
          const sizePrefix = Buffer.alloc(4);
          sizePrefix.writeInt32BE(response.length);
          socket.write(Buffer.concat([sizePrefix, response]));
        } catch (error) {
          console.error(`Dropping a connection: ${error instanceof Error ? error.message : error}`);
          socket.destroy();
          return;
        }
      }
    });
    // The client hanging up is how connections normally end.
    socket.on("error", () => socket.destroy());
  }

  /** The response without its size prefix: the response header, then the body. */
  #respond(request: Request): Buffer {
    const response = new WireWriter().int32(request.correlationId);
    switch (request.apiKey) {
      // ApiVersions always uses the old response header with no tagged fields, so
      // that even a client that doesn't know which versions we speak can read it.
      case ApiKey.API_VERSIONS:
        response.bytes(ApiVersions.respond(request));
        break;
      case ApiKey.DESCRIBE_TOPIC_PARTITIONS:
        response
          .emptyTaggedFields()
          .bytes(DescribeTopicPartitions.respond(request, ClusterMetadata.load(this.logDirectory)));
        break;
      case ApiKey.FETCH:
        response
          .emptyTaggedFields()
          .bytes(Fetch.respond(request, ClusterMetadata.load(this.logDirectory), this.logDirectory));
        break;
      case ApiKey.PRODUCE:
        response
          .emptyTaggedFields()
          .bytes(Produce.respond(request, ClusterMetadata.load(this.logDirectory), this.logDirectory));
        break;
      default:
        throw new Error(`unsupported API key ${request.apiKey}`);
    }
    return response.toBuffer();
  }
}

function parseHeader(message: Buffer): Request {
  const reader = new WireReader(message);
  const apiKey = reader.int16();
  const apiVersion = reader.int16();
  const correlationId = reader.int32();
  const clientId = reader.nullableString();
  reader.skipTaggedFields();
  return { apiKey, apiVersion, correlationId, clientId, body: reader };
}
