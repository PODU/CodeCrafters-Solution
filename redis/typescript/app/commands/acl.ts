import { createHash } from "node:crypto";
import type { Args } from "../args.ts";
import type { Client } from "../client.ts";
import { ArityError, CommandError } from "../errors.ts";
import * as resp from "../resp.ts";
import type { Handlers } from "./types.ts";

type User = { noPassword: boolean; passwordHashes: string[] };

/** Users, their passwords, and AUTH. */
export class Acl {
  // Out of the box the default user needs no password, so everyone gets in.
  private readonly users = new Map<string, User>([["default", { noPassword: true, passwordHashes: [] }]]);

  /** Whether a brand new connection starts out logged in. */
  get passwordlessLogin(): boolean {
    return this.users.get("default")!.noPassword;
  }

  register(handlers: Handlers): void {
    handlers.set("ACL", (client, args) => this.acl(client, args));
    handlers.set("AUTH", (client, args) => this.auth(client, args));
  }

  private acl(client: Client, args: Args): Buffer {
    switch (args.str(1).toUpperCase()) {
      case "WHOAMI":
        return resp.bulk(client.username);
      case "GETUSER":
        return this.describe(args.str(2));
      case "SETUSER": {
        const name = args.str(2);
        let user = this.users.get(name);
        if (user === undefined) {
          user = { noPassword: false, passwordHashes: [] };
          this.users.set(name, user);
        }
        for (const rule of args.strsFrom(3)) {
          apply(user, rule);
        }
        return resp.OK;
      }
      default:
        throw new CommandError(`ERR unknown subcommand '${args.str(1)}'`);
    }
  }

  private describe(name: string): Buffer {
    const user = this.users.get(name);
    if (user === undefined) {
      return resp.NULL_BULK;
    }
    return resp.array([
      resp.bulk("flags"), resp.bulkArray(user.noPassword ? ["nopass"] : []),
      resp.bulk("passwords"), resp.bulkArray(user.passwordHashes),
    ]);
  }

  /** AUTH password, or AUTH username password. */
  private auth(client: Client, args: Args): Buffer {
    if (args.length < 2) {
      throw new ArityError();
    }
    const name = args.length > 2 ? args.str(1) : "default";
    const password = args.str(args.length - 1);
    const user = this.users.get(name);
    if (user === undefined || !(user.noPassword || user.passwordHashes.includes(sha256(password)))) {
      return resp.error("WRONGPASS invalid username-password pair or user is disabled.");
    }
    client.authenticated = true;
    client.username = name;
    return resp.OK;
  }
}

function apply(user: User, rule: string): void {
  const lower = rule.toLowerCase();
  if (rule.startsWith(">")) {
    user.passwordHashes.push(sha256(rule.slice(1)));
    user.noPassword = false;
  } else if (rule.startsWith("<")) {
    const index = user.passwordHashes.indexOf(sha256(rule.slice(1)));
    if (index >= 0) {
      user.passwordHashes.splice(index, 1);
    }
  } else if (lower === "nopass") {
    user.noPassword = true;
    user.passwordHashes.length = 0;
  } else if (lower === "resetpass") {
    user.noPassword = false;
    user.passwordHashes.length = 0;
  } else if (lower !== "on" && lower !== "off") {
    throw new CommandError(`ERR Error in ACL SETUSER modifier '${rule}': Syntax error`);
  }
}

// Like Redis, we only ever keep the hash of a password, never the password itself.
function sha256(password: string): string {
  return createHash("sha256").update(resp.bytes(password)).digest("hex");
}
