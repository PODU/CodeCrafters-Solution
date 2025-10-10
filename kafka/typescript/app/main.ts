import fs from "node:fs";
import { Broker } from "./broker.ts";

const PORT = 9092;
const DEFAULT_LOG_DIRECTORY = "/tmp/kraft-combined-logs";

/** Takes log.dirs from server.properties, the same place a real broker looks. */
function logDirectoryFrom(propertiesFile: string): string {
  let text: string;
  try {
    text = fs.readFileSync(propertiesFile, "utf8");
  } catch {
    return DEFAULT_LOG_DIRECTORY;
  }
  for (const rawLine of text.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (line === "" || line.startsWith("#") || line.startsWith("!")) continue;
    const match = /^([^=:\s]+)\s*[=:\s]\s*(.*)$/.exec(line);
    if (match && match[1] === "log.dirs") {
      // log.dirs can list several directories. We only ever use the first.
      return match[2]!.split(",")[0]!.trim();
    }
  }
  return DEFAULT_LOG_DIRECTORY;
}

const args = process.argv.slice(2);
const logDirectory = args.length > 0 ? logDirectoryFrom(args[0]!) : DEFAULT_LOG_DIRECTORY;
new Broker(PORT, logDirectory).run();
