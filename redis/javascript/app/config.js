"use strict";
// Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET.

class Config {
  constructor(argv) {
    this.values = new Map([
      ["port", "6379"],
      ["dir", process.cwd()],
      ["dbfilename", "dump.rdb"],
      ["appendonly", "no"],
      ["appenddirname", "appendonlydir"],
      ["appendfilename", "appendonly.aof"],
      ["appendfsync", "everysec"],
    ]);
    for (let i = 0; i + 1 < argv.length; i += 2) {
      if (argv[i].startsWith("--")) {
        this.values.set(argv[i].substring(2).toLowerCase(), argv[i + 1]);
      }
    }
  }

  /** Null for settings we've never heard of. */
  get(name) {
    const value = this.values.get(name.toLowerCase());
    return value === undefined ? null : value;
  }

  get port() {
    return Number.parseInt(this.values.get("port"), 10);
  }

  get appendOnly() {
    return this.values.get("appendonly").toLowerCase() === "yes";
  }

  /** "host port" when we're a replica, otherwise null. */
  get replicaOf() {
    return this.get("replicaof");
  }
}

module.exports = { Config };
