package codecrafters_redis

import java.security.MessageDigest
import scala.collection.mutable

final class PubSub {
  private val subscribers = mutable.HashMap.empty[String, mutable.LinkedHashSet[Client]]

  def register(handlers: mutable.Map[String, Handler]): Unit = {
    handlers("SUBSCRIBE") = subscribe
    handlers("UNSUBSCRIBE") = unsubscribe
    handlers("PUBLISH") = publish
  }

  private def subscribe(client: Client, args: Args): Array[Byte] = {
    val channels = args.drop(1)
    if (channels.isEmpty) throw new IndexOutOfBoundsException()
    Resp.concat(channels.map { channel =>
      client.channels += channel
      subscribers.getOrElseUpdate(channel, mutable.LinkedHashSet.empty) += client
      confirmation("subscribe", channel, client)
    })
  }

  private def unsubscribe(client: Client, args: Args): Array[Byte] = {
    // With no channels named, it means every channel we're in.
    val channels = if (args.size > 1) args.drop(1) else client.channels.toVector
    if (channels.isEmpty) Resp.array(Seq(Resp.bulk("unsubscribe"), Resp.NullBulk, Resp.integer(0)))
    else
      Resp.concat(channels.map { channel =>
        leave(client, channel)
        confirmation("unsubscribe", channel, client)
      })
  }

  private def publish(client: Client, args: Args): Array[Byte] = {
    val channel = args(1)
    val listeners = subscribers.get(channel).map(_.toVector).getOrElse(Vector.empty)
    val message = Resp.bulkArray(Seq("message", channel, args(2)))
    listeners.foreach(_.send(message))
    Resp.integer(listeners.size.toLong)
  }

  def unsubscribeAll(client: Client): Unit = client.channels.toVector.foreach(leave(client, _))

  private def leave(client: Client, channel: String): Unit = {
    client.channels -= channel
    subscribers.get(channel).foreach { listeners =>
      listeners -= client
      if (listeners.isEmpty) subscribers.remove(channel)
    }
  }

  private def confirmation(kind: String, channel: String, client: Client): Array[Byte] =
    Resp.array(Seq(Resp.bulk(kind), Resp.bulk(channel), Resp.integer(client.channels.size.toLong)))
}

final class Acl {
  private final class User {
    // volatile because new connections read it without taking the database lock
    @volatile var noPassword = false
    val passwordHashes: mutable.ArrayBuffer[String] = mutable.ArrayBuffer.empty
  }

  // Out of the box the default user needs no password, so everyone gets in.
  private val users = mutable.HashMap("default" -> { val u = new User; u.noPassword = true; u })

  // Does a new connection start out authenticated?
  def passwordlessLogin: Boolean = users("default").noPassword

  def register(handlers: mutable.Map[String, Handler]): Unit = {
    handlers("ACL") = acl
    handlers("AUTH") = auth
  }

  private def acl(client: Client, args: Args): Array[Byte] = args(1).toUpperCase match {
    case "WHOAMI" => Resp.bulk(client.username)
    case "GETUSER" => describe(args(2))
    case "SETUSER" =>
      val user = users.getOrElseUpdate(args(2), new User)
      args.drop(3).foreach(applyRule(user, _))
      Resp.OK
    case _ => throw new CommandError(s"ERR unknown subcommand '${args(1)}'")
  }

  private def describe(name: String): Array[Byte] = users.get(name) match {
    case None => Resp.NullBulk
    case Some(user) =>
      Resp.array(Seq(
        Resp.bulk("flags"), Resp.bulkArray(if (user.noPassword) Seq("nopass") else Seq.empty),
        Resp.bulk("passwords"), Resp.bulkArray(user.passwordHashes)
      ))
  }

  private def applyRule(user: User, rule: String): Unit = {
    if (rule.startsWith(">")) {
      user.passwordHashes += sha256(rule.substring(1))
      user.noPassword = false
    } else if (rule.startsWith("<")) {
      user.passwordHashes -= sha256(rule.substring(1))
    } else if (rule.equalsIgnoreCase("nopass")) {
      user.noPassword = true
      user.passwordHashes.clear()
    } else if (rule.equalsIgnoreCase("resetpass")) {
      user.noPassword = false
      user.passwordHashes.clear()
    } else if (!rule.equalsIgnoreCase("on") && !rule.equalsIgnoreCase("off")) {
      throw new CommandError(s"ERR Error in ACL SETUSER modifier '$rule': Syntax error")
    }
  }

  // AUTH password | AUTH username password
  private def auth(client: Client, args: Args): Array[Byte] = {
    if (args.size < 2) throw new IndexOutOfBoundsException()
    val name = if (args.size > 2) args(1) else "default"
    val password = args.last
    users.get(name) match {
      case Some(user) if user.noPassword || user.passwordHashes.contains(sha256(password)) =>
        client.authenticated = true
        client.username = name
        Resp.OK
      case _ => Resp.error("WRONGPASS invalid username-password pair or user is disabled.")
    }
  }

  // Like Redis, we only ever keep the hash of a password, never the password itself.
  private def sha256(text: String): String =
    MessageDigest.getInstance("SHA-256").digest(Resp.bytes(text)).map(b => f"${b & 0xff}%02x").mkString
}
