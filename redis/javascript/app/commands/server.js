"use strict";
// Commands about the server itself rather than any data.

const resp = require("../resp");
const { CommandError, arg } = require("../errors");

function register(handlers, { config, replication }) {
  handlers.set("PING", (client, args) => {
    if (client.isSubscribed) {
      return resp.bulkArray(["pong", args.length > 1 ? args[1] : ""]);
    }
    return args.length > 1 ? resp.bulk(args[1]) : resp.simple("PONG");
  });

  handlers.set("ECHO", (client, args) => resp.bulk(arg(args, 1)));

  handlers.set("CONFIG", (client, args) => {
    const sub = arg(args, 1);
    if (sub.toUpperCase() !== "GET") {
      throw new CommandError(`ERR CONFIG subcommand '${sub}' isn't supported`);
    }
    const pairs = [];
    for (const name of args.slice(2)) {
      const value = config.get(name);
      if (value !== null) {
        pairs.push(name, value);
      }
    }
    return resp.bulkArray(pairs);
  });

  handlers.set("INFO", () => resp.bulk(replication.info()));

  // redis-cli asks for command docs when it connects. An empty answer keeps it happy.
  handlers.set("COMMAND", () => resp.EMPTY_ARRAY);
}

module.exports = { register };
