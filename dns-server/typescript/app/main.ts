import { Forwarder } from "./forwarder.ts";
import { Server } from "./server.ts";

const DEFAULT_PORT = 2053;

async function main(): Promise<void> {
  const args = process.argv.slice(2);
  let forwarder: Forwarder | null = null;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--resolver" && i + 1 < args.length) {
      forwarder = parseResolver(args[++i]!);
    } else {
      console.error("usage: ./your_program.sh [--resolver <ip>:<port>]");
      process.exit(1);
    }
  }

  // PORT is for running several copies locally; the tester always uses 2053.
  const port = process.env.PORT ? Number(process.env.PORT) : DEFAULT_PORT;

  try {
    await new Server(forwarder).serve(port);
  } catch (error) {
    console.error(`Server stopped: ${error instanceof Error ? error.message : String(error)}`);
    process.exit(1);
  }
}

// "1.2.3.4:53", split at the last colon.
function parseResolver(address: string): Forwarder {
  const colon = address.lastIndexOf(":");
  if (colon < 0) {
    return new Forwarder(unbracket(address), 53);
  }
  const portText = address.substring(colon + 1);
  const port = Number(portText);
  // Mirrors Integer.parseInt + range check; a bad port fails at startup.
  if (!/^[+-]?\d+$/.test(portText) || port < 0 || port > 0xffff) {
    throw new Error(`bad resolver port: ${portText}`);
  }
  return new Forwarder(unbracket(address.substring(0, colon)), port);
}

// "[::1]" -> "::1"
function unbracket(host: string): string {
  return host.startsWith("[") && host.endsWith("]") ? host.slice(1, -1) : host;
}

await main();
