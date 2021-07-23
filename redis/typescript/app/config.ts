import * as path from "node:path";

/** Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET. */
export class Config {
  private readonly values = new Map<string, string>([
    ["port", "6379"],
    ["dir", path.resolve("")],
    ["dbfilename", "dump.rdb"],
    ["appendonly", "no"],
    ["appenddirname", "appendonlydir"],
    ["appendfilename", "appendonly.aof"],
    ["appendfsync", "everysec"],
  ]);

  static fromArgs(args: readonly string[]): Config {
    const config = new Config();
    for (let i = 0; i + 1 < args.length; i += 2) {
      const name = args[i]!;
      if (name.startsWith("--")) {
        config.values.set(name.slice(2).toLowerCase(), args[i + 1]!);
      }
    }
    return config;
  }

  /** Undefined for settings we've never heard of. */
  get(name: string): string | undefined {
    return this.values.get(name.toLowerCase());
  }

  require(name: string): string {
    return this.get(name) ?? "";
  }

  get port(): number {
    return Number.parseInt(this.require("port"), 10);
  }

  get appendOnly(): boolean {
    return this.require("appendonly").toLowerCase() === "yes";
  }

  /** "host port" when we're a replica, otherwise undefined. */
  get replicaOf(): string | undefined {
    return this.get("replicaof");
  }
}
