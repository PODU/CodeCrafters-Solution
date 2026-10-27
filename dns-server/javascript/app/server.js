import dgram from "node:dgram";
import { MAX_PACKET } from "./forwarder.js";
import { CLASS_IN, FormatError, Message, TYPE_A } from "./message.js";

/** Handed out when there's no upstream server, or it had nothing for us. */
const PLACEHOLDER_ADDRESS = Buffer.from([8, 8, 8, 8]);
const PLACEHOLDER_TTL = 60;
const NOT_IMPLEMENTED = 4;
const FORMAT_ERROR = 1;

/** Something went wrong talking to the network, rather than a bug in building the reply. */
class NetworkError extends Error {}

/**
 * Listens for DNS queries over UDP. Each one is answered in its own async
 * call, so a query waiting on the upstream server doesn't hold up the others.
 */
export class Server {
  #forwarder; // null means answer everything ourselves

  constructor(forwarder) {
    this.#forwarder = forwarder;
  }

  serve(port, onError) {
    const socket = dgram.createSocket("udp4");
    socket.on("error", onError);
    socket.on("message", (packet, client) => {
      // Forwarding can take a while, so don't make other clients wait behind it.
      this.#respond(socket, packet.subarray(0, MAX_PACKET), client);
    });
    socket.bind(port, () => console.log(`Listening on UDP port ${port}`));
  }

  async #respond(socket, request, client) {
    const from = `${client.address}:${client.port}`;
    try {
      const reply = await this.answer(request);
      if (reply !== null) {
        await new Promise((resolve, reject) => {
          socket.send(reply, client.port, client.address, (error) =>
            error ? reject(new NetworkError(error.message)) : resolve(),
          );
        });
      }
    } catch (error) {
      if (error instanceof NetworkError) {
        console.error(`Couldn't answer ${from}: ${error.message}`);
      } else {
        // A bug rather than a network problem: report it in full, but keep serving everyone else.
        console.error(`Unexpected error answering ${from}:`, error);
      }
    }
  }

  /** Builds the reply to one request, or resolves to null when it's too broken to reply to. */
  async answer(request) {
    let query;
    try {
      query = Message.parse(request);
    } catch (error) {
      if (!(error instanceof FormatError)) {
        throw error;
      }
      // We can still say "format error", as long as there's an ID to reply to.
      if (request.length < 2) {
        return null;
      }
      return reply(request.readUInt16BE(0), 0, false, FORMAT_ERROR, [], []);
    }

    const { header } = query;
    if (header.response) {
      return null; // someone sent us a reply; answering it could start an endless back-and-forth
    }
    if (header.opcode !== 0) {
      // Only standard queries (opcode 0) are supported.
      return reply(header.id, header.opcode, header.recursionDesired, NOT_IMPLEMENTED, query.questions, []);
    }

    // Ask about every question at once, so that several questions take no
    // longer than one. The answers still go out in question order, and every
    // lookup has finished before any failure is reported.
    const results = await Promise.allSettled(
      query.questions.map((question) => this.#answersFor(question, header.recursionDesired)),
    );
    const answers = [];
    for (const result of results) {
      if (result.status === "rejected") {
        throw new NetworkError("couldn't resolve a question", { cause: result.reason });
      }
      answers.push(...result.value);
    }
    return reply(header.id, 0, header.recursionDesired, 0, query.questions, answers);
  }

  async #answersFor(question, recursionDesired) {
    if (this.#forwarder !== null) {
      const upstream = await this.#forwarder.resolve(question, recursionDesired);
      if (upstream !== null && upstream.length > 0) {
        return upstream;
      }
    }
    // Nobody to ask, or they didn't know: answer A questions with a fixed address.
    if (question.type === TYPE_A && question.questionClass === CLASS_IN) {
      return [
        { name: question.name, type: TYPE_A, recordClass: CLASS_IN, ttl: PLACEHOLDER_TTL, data: PLACEHOLDER_ADDRESS },
      ];
    }
    return [];
  }
}

function reply(id, opcode, recursionDesired, responseCode, questions, answers) {
  const header = {
    id,
    response: true,
    opcode,
    authoritative: false,
    truncated: false,
    recursionDesired,
    recursionAvailable: false,
    responseCode,
  };
  return new Message(header, questions, answers).toBytes();
}
