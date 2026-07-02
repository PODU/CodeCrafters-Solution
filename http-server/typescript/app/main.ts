import { Routes } from "./routes.ts";
import { Server } from "./server.ts";

const DEFAULT_PORT = 4221;

async function main(): Promise<void> {
  const args = process.argv.slice(2);
  let directory: string | null = null;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--directory" && i + 1 < args.length) {
      directory = args[++i]!;
    } else {
      console.error("usage: ./your_program.sh [--directory <dir>]");
      process.exit(1);
    }
  }

  // PORT is for running several copies locally; the tester always uses 4221.
  const port = process.env.PORT ? Number(process.env.PORT) : DEFAULT_PORT;

  try {
    await new Server(new Routes(directory)).serve(port);
  } catch (error) {
    console.error(`Server stopped: ${error instanceof Error ? error.message : String(error)}`);
    process.exit(1);
  }
}

await main();
