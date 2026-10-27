import { Forwarder } from "./forwarder.js";
import { Server } from "./server.js";

/** PORT is only there so several copies can run side by side when testing locally. */
const PORT = process.env.PORT ? Number(process.env.PORT) : 2053;

/** ./your_program.sh [--resolver <ip>:<port>] */
function main() {
  const args = process.argv.slice(2);
  let forwarder = null;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--resolver" && i + 1 < args.length) {
      forwarder = parseAddress(args[++i]);
    } else {
      process.stderr.write("usage: ./your_program.sh [--resolver <ip>:<port>]\n");
      process.exit(1);
    }
  }

  new Server(forwarder).serve(PORT, (error) => {
    process.stderr.write(`Server stopped: ${error.message}\n`);
    process.exit(1);
  });
}

/** "1.2.3.4:53". The port is split off at the last colon. */
function parseAddress(address) {
  const colon = address.lastIndexOf(":");
  if (colon < 0) {
    return new Forwarder(address, 53);
  }
  return new Forwarder(address.substring(0, colon), parsePort(address.substring(colon + 1)));
}

/** A bad port is a mistake on the command line, so it stops the program, as it does in the Java version. */
function parsePort(text) {
  const port = /^[+-]?\d+$/.test(text) ? Number(text) : NaN;
  if (!(port >= 0 && port <= 0xffff)) {
    throw new Error(`bad port: ${text}`);
  }
  return port;
}

main();
