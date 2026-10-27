import dgram from "node:dgram";
import net from "node:net";
import { Message } from "./message.js";

// Clients usually give up after about two seconds, so leave time to answer them anyway.
const TIMEOUT_MILLIS = 1000;

/** The Java version reads into a 4096-byte buffer, and anything past that is cut off. */
export const MAX_PACKET = 4096;

/**
 * Passes questions on to another DNS server. That server only answers
 * messages with a single question in them, so each question goes on its own.
 */
export class Forwarder {
  #host;
  #port;

  /** host may be an IPv6 address in brackets, like "[::1]". */
  constructor(host, port) {
    this.#host = host.startsWith("[") && host.endsWith("]") ? host.slice(1, -1) : host;
    this.#port = port;
  }

  /** Resolves to the upstream server's answers to one question, or null if it never replied. */
  async resolve(question, recursionDesired) {
    // A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
    const id = Math.floor(Math.random() * 0x10000);
    const query = new Message(
      {
        id,
        response: false,
        opcode: 0,
        authoritative: false,
        truncated: false,
        recursionDesired,
        recursionAvailable: false,
        responseCode: 0,
      },
      [question],
    );
    const bytes = query.toBytes();

    // Each query gets its own socket, so replies can't get mixed up between queries.
    const socket = dgram.createSocket(net.isIPv6(this.#host) ? "udp6" : "udp4");
    return new Promise((resolve, reject) => {
      let done = false;
      const finish = (settle, value) => {
        if (done) {
          return;
        }
        done = true;
        clearTimeout(timer);
        socket.close();
        settle(value);
      };
      // One deadline for the whole wait, so stray packets can't stretch it.
      const timer = setTimeout(() => finish(resolve, null), TIMEOUT_MILLIS);

      socket.on("error", (error) => finish(reject, error));
      socket.on("message", (packet) => {
        let reply;
        try {
          reply = Message.parse(packet.subarray(0, MAX_PACKET));
        } catch {
          return; // garbled; keep waiting for the real reply
        }
        if (reply.header.response && reply.header.id === id) {
          finish(resolve, reply.answers);
        }
      });
      socket.send(bytes, this.#port, this.#host, (error) => {
        if (error) {
          finish(reject, error);
        }
      });
    });
  }
}
