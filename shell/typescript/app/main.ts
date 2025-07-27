import { Shell } from "./shell.ts";

// Ctrl-C goes to the whole foreground process group. It should stop the running
// command and leave the shell alone. A handler, unlike ignoring it, resets on exec.
process.on("SIGINT", () => {});

const status = await new Shell().run();
process.exit(status);
