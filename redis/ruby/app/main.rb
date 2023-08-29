# frozen_string_literal: true

require_relative "commands"
require_relative "config"
require_relative "database"
require_relative "server"

$stdout.sync = true
Thread.report_on_exception = false

config = Config.from_args(ARGV)
commands = Commands.new(Database.new, config)
commands.restore_persisted_data
Server.new(config, commands).run
