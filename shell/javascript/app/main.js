const { Shell } = require("./shell");

// Ctrl-C goes to the whole foreground process group. It should stop the running
// command and leave the shell alone. A handler, unlike ignoring it, resets on exec.
process.on("SIGINT", () => {});

new Shell().run().then((status) => process.exit(status));
