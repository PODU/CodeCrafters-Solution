// Listens for clients and answers their requests. Node's event loop serves
// every connection at once, and requests on one connection are answered in order.
import net from "node:net";
import { WireReader, WireWriter } from "./wire.js";
import { ApiKey } from "./api_keys.js";
import { ClusterMetadata } from "./cluster_metadata.js";
import * as ApiVersions from "./api_versions.js";
import * as DescribeTopicPartitions from "./describe_topic_partitions.js";
import * as Fetch from "./fetch.js";
import * as Produce from "./produce.js";

export class Broker {
  constructor(port, logDirectory) {
    this.port = port;
    this.logDirectory = logDirectory;
  }

  run() {
    const server = net.createServer((socket) => this.#serve(socket));
    // Node sets SO_REUSEADDR on listening sockets, so a quick restart doesn't trip over the old one.
    server.listen(this.port);
    return server;
  }

  #serve(socket) {
    socket.setNoDelay(true);
    let pending = Buffer.alloc(0);
    socket.on("data", (chunk) => {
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
          console.error(`Dropping a connection: ${error.message}`);
          socket.destroy();
          return;
        }
      }
    });
    // The client hanging up is how connections normally end.
    socket.on("error", () => socket.destroy());
  }

  /** The response without its size prefix: the response header, then the body. */
  #respond(request) {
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

/** Every request starts with this header (version 2), then the API's own body. */
function parseHeader(message) {
  const reader = new WireReader(message);
  const apiKey = reader.int16();
  const apiVersion = reader.int16();
  const correlationId = reader.int32();
  const clientId = reader.nullableString();
  reader.skipTaggedFields();
  return { apiKey, apiVersion, correlationId, clientId, body: reader };
}
