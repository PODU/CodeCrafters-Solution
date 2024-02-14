"use strict";
// Users, their passwords, and AUTH.

const crypto = require("crypto");
const resp = require("../resp");
const { CommandError, WrongArgs, arg } = require("../errors");

// Like Redis, we only ever keep the hash of a password, never the password itself.
function sha256(text) {
  return crypto.createHash("sha256").update(Buffer.from(text, "latin1")).digest("hex");
}

class Acl {
  constructor() {
    // Out of the box the default user needs no password, so everyone gets in.
    this.users = new Map([["default", { noPassword: true, passwordHashes: [] }]]);
  }

  /** Whether a brand new connection starts out logged in. */
  passwordlessLogin() {
    return this.users.get("default").noPassword;
  }

  register(handlers) {
    handlers.set("ACL", (client, args) => this.acl(client, args));
    handlers.set("AUTH", (client, args) => this.auth(client, args));
  }

  acl(client, args) {
    const sub = arg(args, 1);
    switch (sub.toUpperCase()) {
      case "WHOAMI":
        return resp.bulk(client.username);
      case "GETUSER":
        return this.describe(arg(args, 2));
      case "SETUSER": {
        const name = arg(args, 2);
        if (!this.users.has(name)) {
          this.users.set(name, { noPassword: false, passwordHashes: [] });
        }
        const user = this.users.get(name);
        for (const rule of args.slice(3)) {
          apply(user, rule);
        }
        return resp.OK;
      }
      default:
        throw new CommandError(`ERR unknown subcommand '${sub}'`);
    }
  }

  describe(name) {
    const user = this.users.get(name);
    if (!user) {
      return resp.NULL_BULK;
    }
    return resp.array([
      resp.bulk("flags"),
      resp.bulkArray(user.noPassword ? ["nopass"] : []),
      resp.bulk("passwords"),
      resp.bulkArray(user.passwordHashes),
    ]);
  }

  /** AUTH password, or AUTH username password. */
  auth(client, args) {
    if (args.length < 2) {
      throw new WrongArgs();
    }
    const name = args.length > 2 ? args[1] : "default";
    const password = args[args.length - 1];
    const user = this.users.get(name);
    if (!user || !(user.noPassword || user.passwordHashes.includes(sha256(password)))) {
      return resp.error("WRONGPASS invalid username-password pair or user is disabled.");
    }
    client.authenticated = true;
    client.username = name;
    return resp.OK;
  }
}

function apply(user, rule) {
  const lower = rule.toLowerCase();
  if (rule.startsWith(">")) {
    user.passwordHashes.push(sha256(rule.substring(1)));
    user.noPassword = false;
  } else if (rule.startsWith("<")) {
    const at = user.passwordHashes.indexOf(sha256(rule.substring(1)));
    if (at >= 0) {
      user.passwordHashes.splice(at, 1);
    }
  } else if (lower === "nopass") {
    user.noPassword = true;
    user.passwordHashes = [];
  } else if (lower === "resetpass") {
    user.noPassword = false;
    user.passwordHashes = [];
  } else if (lower !== "on" && lower !== "off") {
    throw new CommandError(`ERR Error in ACL SETUSER modifier '${rule}': Syntax error`);
  }
}

module.exports = { Acl };
