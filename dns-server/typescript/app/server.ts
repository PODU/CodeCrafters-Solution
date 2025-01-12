import { createSocket, type RemoteInfo, type Socket } from "node:dgram";
import type { Forwarder } from "./forwarder.ts";
import {
  CLASS_IN,
  messageToBytes,
  parseMessage,
  type Message,
  type Question,
  type ResourceRecord,
  TYPE_A,
} from "./message.ts";

// Used when there's no upstream, or it had nothing.
const PLACEHOLDER_ADDRESS = Buffer.from([8, 8, 8, 8]);
const PLACEHOLDER_TTL = 60;
const NOT_IMPLEMENTED = 4;
const FORMAT_ERROR = 1;
const MAX_PACKET = 4096;

// Each query is handled independently so a slow upstream lookup doesn't block others.
export class Server {
  constructor(private readonly forwarder: Forwarder | null) {}

  // Only settles (rejects) if the socket errors.
  serve(port: number): Promise<never> {
    return new Promise((_, reject) => {
      const socket = createSocket("udp4");
      socket.on("error", reject);
      socket.on("message", (packet, client) => {
        void this.respond(socket, Buffer.from(packet.subarray(0, MAX_PACKET)), client);
      });
      socket.bind(port, () => {
        console.log(`Listening on UDP port ${port}`);
      });
    });
  }

  private async respond(socket: Socket, request: Buffer, client: RemoteInfo): Promise<void> {
    const clientName = `/${client.address}:${client.port}`;
    try {
      const reply = await this.answer(request);
      if (reply !== null) {
        socket.send(reply, client.port, client.address, (error) => {
          if (error) {
            console.error(`Couldn't answer ${clientName}: ${error.message}`);
          }
        });
      }
    } catch (error) {
      console.error(`Couldn't answer ${clientName}: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  // null = too broken to reply to
  async answer(request: Buffer): Promise<Buffer | null> {
    let query: Message;
    try {
      query = parseMessage(request);
    } catch {
      // FORMERR, as long as we have an ID to echo back.
      if (request.length < 2) {
        return null;
      }
      return reply(request.readUInt16BE(0), 0, false, FORMAT_ERROR, [], []);
    }

    const { header } = query;
    if (header.response) {
      return null; // never answer a response, or two servers could ping-pong forever
    }
    if (header.opcode !== 0) {
      return reply(header.id, header.opcode, header.recursionDesired, NOT_IMPLEMENTED, query.questions, []);
    }

    // Resolve in parallel; Promise.all keeps question order.
    let perQuestion: ResourceRecord[][];
    try {
      perQuestion = await Promise.all(
        query.questions.map((question) => this.answersFor(question, header.recursionDesired)),
      );
    } catch {
      throw new Error("couldn't resolve a question");
    }
    return reply(header.id, 0, header.recursionDesired, 0, query.questions, perQuestion.flat());
  }

  private async answersFor(question: Question, recursionDesired: boolean): Promise<ResourceRecord[]> {
    if (this.forwarder !== null) {
      const upstream = await this.forwarder.resolve(question, recursionDesired);
      if (upstream !== null && upstream.length > 0) {
        return upstream;
      }
    }
    if (question.type === TYPE_A && question.questionClass === CLASS_IN) {
      return [
        { name: question.name, type: TYPE_A, recordClass: CLASS_IN, ttl: PLACEHOLDER_TTL, data: PLACEHOLDER_ADDRESS },
      ];
    }
    return [];
  }
}

function reply(
  id: number,
  opcode: number,
  recursionDesired: boolean,
  responseCode: number,
  questions: Question[],
  answers: ResourceRecord[],
): Buffer {
  return messageToBytes({
    header: {
      id,
      response: true,
      opcode,
      authoritative: false,
      truncated: false,
      recursionDesired,
      recursionAvailable: false,
      responseCode,
    },
    questions,
    answers,
    authorities: [],
    additionals: [],
  });
}
