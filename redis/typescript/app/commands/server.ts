import type { Config } from "../config.ts";
import { CommandError } from "../errors.ts";
import * as resp from "../resp.ts";
import type { Replication } from "./replication.ts";
import type { Handlers } from "./types.ts";

/** Commands about the server itself rather than any data. */
export function registerServer(handlers: Handlers, config: Config, replication: Replication): void {
  handlers.set("PING", (client, args) => {
    if (client.isSubscribed) {
      return resp.bulkArray(["pong", args.length > 1 ? args.buf(1) : ""]);
    }
    return args.length > 1 ? resp.bulk(args.buf(1)) : resp.simple("PONG");
  });
  handlers.set("ECHO", (_client, args) => resp.bulk(args.buf(1)));
  handlers.set("INFO", () => resp.bulk(replication.info()));
  // redis-cli asks for command docs when it connects. An empty answer keeps it happy.
  handlers.set("COMMAND", () => resp.EMPTY_ARRAY);
  handlers.set("CONFIG", (_client, args) => {
    if (args.str(1).toUpperCase() !== "GET") {
      throw new CommandError(`ERR CONFIG subcommand '${args.str(1)}' isn't supported`);
    }
    const pairs: string[] = [];
    for (const name of args.strsFrom(2)) {
      const value = config.get(name);
      if (value !== undefined) {
        pairs.push(name, value);
      }
    }
    return resp.bulkArray(pairs);
  });
}
