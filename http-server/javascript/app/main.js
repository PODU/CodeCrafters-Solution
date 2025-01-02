import { Routes } from "./routes.js";
import { Server } from "./server.js";

/** PORT is only there so several copies can run side by side when testing locally. */
const PORT = process.env.PORT ? Number(process.env.PORT) : 4221;

/** ./your_program.sh [--directory <dir>] */
function main() {
  const args = process.argv.slice(2);
  let directory = null;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--directory" && i + 1 < args.length) {
      directory = args[++i];
    } else {
      process.stderr.write("usage: ./your_program.sh [--directory <dir>]\n");
      process.exit(1);
    }
  }

  new Server(new Routes(directory)).serve(PORT, (error) => {
    process.stderr.write(`Server stopped: ${error.message}\n`);
    process.exit(1);
  });
}

main();
