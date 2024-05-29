using CodecraftersRedis;

var config = Config.FromArgs(args);
var commands = new Commands(new Database(), config);
commands.RestorePersistedData();
new Server(config, commands).Run();
