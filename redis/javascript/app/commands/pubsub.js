"use strict";
// Pub/sub: SUBSCRIBE, UNSUBSCRIBE and PUBLISH.

const resp = require("../resp");
const { WrongArgs, arg } = require("../errors");

class PubSub {
  constructor() {
    /** channel -> Set of clients, in the order they subscribed */
    this.subscribers = new Map();
  }

  register(handlers) {
    handlers.set("SUBSCRIBE", (client, args) => this.subscribe(client, args));
    handlers.set("UNSUBSCRIBE", (client, args) => this.unsubscribe(client, args));
    handlers.set("PUBLISH", (client, args) => this.publish(client, args));
  }

  /** One confirmation per channel, all sent back together. */
  subscribe(client, args) {
    const channels = args.slice(1);
    if (channels.length === 0) {
      throw new WrongArgs();
    }
    return channels
      .map((channel) => {
        client.channels.add(channel);
        if (!this.subscribers.has(channel)) {
          this.subscribers.set(channel, new Set());
        }
        this.subscribers.get(channel).add(client);
        return confirmation("subscribe", channel, client);
      })
      .join("");
  }

  unsubscribe(client, args) {
    // With no channels named, it means every channel we're in.
    const channels = args.length > 1 ? args.slice(1) : [...client.channels];
    if (channels.length === 0) {
      return resp.array([resp.bulk("unsubscribe"), resp.NULL_BULK, resp.integer(0)]);
    }
    return channels
      .map((channel) => {
        this.leave(client, channel);
        return confirmation("unsubscribe", channel, client);
      })
      .join("");
  }

  publish(client, args) {
    const channel = arg(args, 1);
    const listeners = this.subscribers.get(channel) || new Set();
    const message = resp.bulkArray(["message", channel, arg(args, 2)]);
    for (const listener of listeners) {
      listener.send(message);
    }
    return resp.integer(listeners.size);
  }

  unsubscribeAll(client) {
    for (const channel of [...client.channels]) {
      this.leave(client, channel);
    }
  }

  leave(client, channel) {
    client.channels.delete(channel);
    const listeners = this.subscribers.get(channel);
    if (listeners) {
      listeners.delete(client);
      if (listeners.size === 0) {
        this.subscribers.delete(channel);
      }
    }
  }
}

function confirmation(kind, channel, client) {
  return resp.array([resp.bulk(kind), resp.bulk(channel), resp.integer(client.channels.size)]);
}

module.exports = { PubSub };
