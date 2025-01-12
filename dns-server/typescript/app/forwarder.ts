import { createSocket } from "node:dgram";
import { randomInt } from "node:crypto";
import { isIPv6 } from "node:net";
import { messageToBytes, parseMessage, type Question, type ResourceRecord } from "./message.ts";

// Clients typically give up around 2s, so leave room to still answer them.
const TIMEOUT_MS = 1000;
const MAX_PACKET = 4096; // same as the server

// The upstream resolver only handles single-question messages, so questions go one at a time.
export class Forwarder {
  constructor(
    private readonly host: string,
    private readonly port: number,
  ) {}

  // null on timeout
  resolve(question: Question, recursionDesired: boolean): Promise<ResourceRecord[] | null> {
    // Fresh ID so a late reply to an earlier query can't be mistaken for this one.
    const id = randomInt(0x10000);
    const query = messageToBytes({
      header: {
        id,
        response: false,
        opcode: 0,
        authoritative: false,
        truncated: false,
        recursionDesired,
        recursionAvailable: false,
        responseCode: 0,
      },
      questions: [question],
      answers: [],
      authorities: [],
      additionals: [],
    });

    // One socket per query so replies can't cross.
    const socket = createSocket(isIPv6(this.host) ? "udp6" : "udp4");
    return new Promise<ResourceRecord[] | null>((resolve, reject) => {
      // Fixed deadline; stray packets don't extend it.
      const timer = setTimeout(() => finish(() => resolve(null)), TIMEOUT_MS);
      let settled = false;
      const finish = (settle: () => void): void => {
        if (settled) {
          return; // e.g. send failed after we'd already timed out
        }
        settled = true;
        clearTimeout(timer);
        socket.close();
        settle();
      };

      socket.on("error", (error) => finish(() => reject(error)));
      socket.on("message", (packet) => {
        let reply;
        try {
          reply = parseMessage(packet.subarray(0, MAX_PACKET));
        } catch {
          return; // garbage, keep waiting
        }
        if (reply.header.response && reply.header.id === id) {
          finish(() => resolve(reply.answers));
        }
      });
      socket.send(query, this.port, this.host, (error) => {
        if (error) {
          finish(() => reject(error));
        }
      });
    });
  }
}
