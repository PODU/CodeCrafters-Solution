"use strict";
// Entry point: node app/main.js [--port N] [--dir D --dbfilename F] [--appendonly yes] [--replicaof "host port"]

const { Config } = require("./config");
const { Database } = require("./database");
const { Commands } = require("./commands");
const { Server } = require("./server");
const replicaLink = require("./replicaLink");

const config = new Config(process.argv.slice(2));
const commands = new Commands(new Database(), config);
commands.restorePersistedData();

new Server(config, commands).listen(() => {
  if (config.replicaOf !== null) {
    replicaLink.follow(config.replicaOf, config.port, commands);
  }
});
