import type { Client } from "../client.ts";
import { ArityError } from "../errors.ts";
import * as resp from "../resp.ts";
import type { Handlers } from "./types.ts";

export class PubSub {
  private readonly subscribers = new Map<string, Set<Client>>();

  register(handlers: Handlers): void {
    handlers.set("SUBSCRIBE", (client, args) => {
      const channels = args.strsFrom(1);
      if (channels.length === 0) {
        throw new ArityError();
      }
      // One confirmation per channel, all sent back together.
      return Buffer.concat(channels.map((channel) => {
        client.channels.add(channel);
        let listeners = this.subscribers.get(channel);
        if (listeners === undefined) {
          listeners = new Set();
          this.subscribers.set(channel, listeners);
        }
        listeners.add(client);
        return confirmation("subscribe", channel, client);
      }));
    });

    handlers.set("UNSUBSCRIBE", (client, args) => {
      // With no channels named, it means every channel we're in.
      const channels = args.length > 1 ? args.strsFrom(1) : [...client.channels];
      if (channels.length === 0) {
        return resp.array([resp.bulk("unsubscribe"), resp.NULL_BULK, resp.integer(0)]);
      }
      return Buffer.concat(channels.map((channel) => {
        this.leave(client, channel);
        return confirmation("unsubscribe", channel, client);
      }));
    });

    handlers.set("PUBLISH", (_client, args) => {
      const channel = args.str(1);
      const message = resp.bulkArray(["message", channel, args.buf(2)]);
      const listeners = this.subscribers.get(channel) ?? new Set<Client>();
      for (const listener of listeners) {
        listener.send(message);
      }
      return resp.integer(listeners.size);
    });
  }

  unsubscribeAll(client: Client): void {
    for (const channel of [...client.channels]) {
      this.leave(client, channel);
    }
  }

  private leave(client: Client, channel: string): void {
    client.channels.delete(channel);
    const listeners = this.subscribers.get(channel);
    if (listeners !== undefined) {
      listeners.delete(client);
      if (listeners.size === 0) {
        this.subscribers.delete(channel);
      }
    }
  }
}

function confirmation(kind: string, channel: string, client: Client): Buffer {
  return resp.array([resp.bulk(kind), resp.bulk(channel), resp.integer(client.channels.size)]);
}
