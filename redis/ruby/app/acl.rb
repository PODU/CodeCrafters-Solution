# frozen_string_literal: true

begin
  require "digest/sha2" # defines Digest::SHA256 up front (plain "digest" loads it lazily)
rescue LoadError
  require "openssl"
end
require_relative "errors"
require_relative "resp"

# Users, their passwords, and AUTH.
class Acl
  User = Struct.new(:no_password, :password_hashes)

  def initialize
    # Out of the box the default user needs no password, so everyone gets in.
    @users = { "default" => User.new(true, []) }
  end

  # Whether a brand new connection starts out logged in.
  def passwordless_login?
    @users["default"].no_password
  end

  def register(handlers)
    handlers["ACL"] = method(:acl)
    handlers["AUTH"] = method(:auth)
  end

  private

  def acl(client, args)
    case args.fetch(1).upcase
    when "WHOAMI" then Resp.bulk(client.username)
    when "GETUSER" then describe(args.fetch(2))
    when "SETUSER"
      name = args.fetch(2)
      user = (@users[name] ||= User.new(false, []))
      args.drop(3).each { |rule| apply(user, rule) }
      Resp::OK
    else
      raise CommandError, "ERR unknown subcommand '#{args[1]}'"
    end
  end

  def describe(name)
    user = @users[name]
    return Resp::NULL_BULK if user.nil?

    Resp.array([
                 Resp.bulk("flags"), Resp.bulk_array(user.no_password ? ["nopass"] : []),
                 Resp.bulk("passwords"), Resp.bulk_array(user.password_hashes)
               ])
  end

  def apply(user, rule)
    if rule.start_with?(">")
      user.password_hashes << sha256(rule.byteslice(1, rule.bytesize - 1))
      user.no_password = false
    elsif rule.start_with?("<")
      index = user.password_hashes.index(sha256(rule.byteslice(1, rule.bytesize - 1)))
      user.password_hashes.delete_at(index) unless index.nil?
    elsif rule.casecmp?("nopass")
      user.no_password = true
      user.password_hashes.clear
    elsif rule.casecmp?("resetpass")
      user.no_password = false
      user.password_hashes.clear
    elsif !rule.casecmp?("on") && !rule.casecmp?("off")
      raise CommandError, "ERR Error in ACL SETUSER modifier '#{rule}': Syntax error"
    end
  end

  # AUTH password, or AUTH username password.
  def auth(client, args)
    raise WrongArity if args.size < 2

    name = args.size > 2 ? args[1] : "default"
    password = args[-1]
    user = @users[name]
    unless user && (user.no_password || user.password_hashes.include?(sha256(password)))
      return Resp.error("WRONGPASS invalid username-password pair or user is disabled.")
    end

    client.authenticated = true
    client.username = name
    Resp::OK
  end

  # Like Redis, we only ever keep the hash of a password, never the password itself.
  def sha256(text)
    defined?(Digest::SHA256) ? Digest::SHA256.hexdigest(text) : OpenSSL::Digest::SHA256.hexdigest(text)
  end
end
