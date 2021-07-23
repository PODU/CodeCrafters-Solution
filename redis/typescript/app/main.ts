import { Commands } from "./commands/router.ts";
import { Config } from "./config.ts";
import { followMaster } from "./replicaLink.ts";
import { Server } from "./server.ts";

const config = Config.fromArgs(process.argv.slice(2));
const commands = new Commands(config);
commands.restorePersistedData();

new Server(commands).listen(config.port, () => {
  const replicaOf = config.replicaOf;
  if (replicaOf !== undefined) {
    const [host = "localhost", port = "6379"] = replicaOf.trim().split(/\s+/);
    followMaster(host, Number.parseInt(port, 10), config.port, commands);
  }
});
