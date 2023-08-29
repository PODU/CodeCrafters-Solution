# frozen_string_literal: true

# Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET.
class Config
  def self.from_args(argv)
    config = new
    i = 0
    while i + 1 < argv.size
      config.set(argv[i].b.byteslice(2..).downcase, argv[i + 1].b) if argv[i].start_with?("--")
      i += 2
    end
    config
  end

  def initialize
    @values = {
      "port" => "6379",
      "dir" => Dir.pwd.b,
      "dbfilename" => "dump.rdb",
      "appendonly" => "no",
      "appenddirname" => "appendonlydir",
      "appendfilename" => "appendonly.aof",
      "appendfsync" => "everysec"
    }
  end

  def set(name, value)
    @values[name] = value
  end

  # Nil for settings we've never heard of.
  def get(name)
    @values[name.downcase]
  end

  def port
    Integer(@values["port"], 10)
  end

  def append_only?
    @values["appendonly"].casecmp?("yes")
  end

  # "host port" when we're a replica, otherwise nil.
  def replica_of
    @values["replicaof"]
  end
end
