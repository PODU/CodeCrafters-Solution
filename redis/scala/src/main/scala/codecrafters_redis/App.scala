package codecrafters_redis

// your_program.sh runs codecrafters_redis.Server, hence the name.
object Server {
  def main(args: Array[String]): Unit = {
    val config = Config.fromArgs(args)
    val commands = new Commands(new Database, config)
    commands.restorePersistedData()
    new Listener(config, commands).run()
  }
}
