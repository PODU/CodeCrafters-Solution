fun main(args: Array<String>) {
    val config = Config.fromArgs(args)
    val commands = Commands(Database(), config)
    commands.restorePersistedData()
    Server(config, commands).run()
}
