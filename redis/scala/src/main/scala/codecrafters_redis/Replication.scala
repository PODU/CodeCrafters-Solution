package codecrafters_redis

import java.io.{BufferedOutputStream, IOException, OutputStream}
import java.net.Socket
import java.util.Base64
import scala.collection.mutable

// Master side: handshake, write propagation, WAIT.
final class Replication(db: Database, config: Config) {
  import Replication.*

  private val isReplica = config.replicaOf.isDefined
  private val replicas = mutable.ArrayBuffer.empty[Client]

  // Bytes streamed to replicas since startup.
  private var offset = 0L

  def register(handlers: mutable.Map[String, Handler]): Unit = {
    handlers("REPLCONF") = replconf
    handlers("PSYNC") = psync
    handlers("WAIT") = waitForReplicas
  }

  def info: String =
    "# Replication\r\n" +
      s"role:${if (isReplica) "slave" else "master"}\r\n" +
      s"connected_slaves:${replicas.size}\r\n" +
      s"master_replid:$ReplicationId\r\n" +
      s"master_repl_offset:$offset\r\n"

  private def replconf(client: Client, args: Args): Array[Byte] = {
    if (args(1).equalsIgnoreCase("ACK")) {
      // A replica answering our GETACK. WAIT might be waiting for exactly this.
      client.acknowledgedOffset = args(2).toLong
      db.wakeWaiters()
      null
    } else Resp.OK // listening-port and capa are only informational
  }

  // Always a full resync with an empty snapshot.
  private def psync(client: Client, args: Args): Array[Byte] = {
    replicas += client
    Resp.concat(Seq(
      Resp.simple(s"FULLRESYNC $ReplicationId $offset"),
      Resp.bytes("$" + EmptySnapshot.length + "\r\n"),
      EmptySnapshot
    ))
  }

  def propagate(command: Args): Unit = {
    if (replicas.nonEmpty) {
      val encoded = Resp.bulkArray(command)
      replicas.foreach(_.send(encoded))
      offset += encoded.length
    }
  }

  def forget(client: Client): Unit = replicas -= client

  // WAIT numreplicas timeout
  private def waitForReplicas(client: Client, args: Args): Array[Byte] = {
    val wanted = args(1).toInt
    val timeoutMillis = args(2).toLong

    // Nothing's been written yet, so every replica is trivially up to date.
    if (offset == 0 || replicas.isEmpty) Resp.integer(replicas.size.toLong)
    else {
      val target = offset
      replicas.foreach(_.send(GetAck))
      offset += GetAck.length

      val deadline = if (timeoutMillis == 0) Long.MaxValue else System.currentTimeMillis() + timeoutMillis
      try {
        while (caughtUp(target) < wanted && (deadline == Long.MaxValue || deadline - System.currentTimeMillis() > 0)) {
          db.awaitChange(deadline)
        }
      } catch {
        case _: InterruptedException => Thread.currentThread().interrupt()
      }
      Resp.integer(caughtUp(target).toLong)
    }
  }

  private def caughtUp(target: Long): Int = replicas.count(_.acknowledgedOffset >= target)
}

object Replication {
  private val ReplicationId = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb"

  // A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
  private val EmptySnapshot: Array[Byte] = Base64.getDecoder.decode(
    "UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog=="
  )

  private val GetAck = Resp.bulkArray(Seq("REPLCONF", "GETACK", "*"))

  def isGetAck(command: Args): Boolean =
    command.size >= 2 && command(0).equalsIgnoreCase("REPLCONF") && command(1).equalsIgnoreCase("GETACK")
}

// Replica side.
final class ReplicaLink(masterHost: String, masterPort: Int, ourPort: Int, commands: Commands) extends Runnable {
  override def run(): Unit = {
    try {
      val socket = new Socket(masterHost, masterPort)
      try {
        val out = new BufferedOutputStream(socket.getOutputStream)
        val reader = new RespReader(socket.getInputStream)

        send(out, "PING")
        reader.readLine()
        send(out, "REPLCONF", "listening-port", ourPort.toString)
        reader.readLine()
        send(out, "REPLCONF", "capa", "psync2")
        reader.readLine()
        send(out, "PSYNC", "?", "-1")
        reader.readLine() // +FULLRESYNC <id> <offset>
        commands.loadSnapshot(reader.readSnapshot())

        followMaster(new Client(out, true), reader)
      } finally socket.close()
    } catch {
      case e: IOException => println(s"Lost the connection to the master: ${e.getMessage}")
    }
  }

  // Apply the master's writes silently; only GETACK gets a reply.
  private def followMaster(master: Client, reader: RespReader): Unit = {
    var processed = 0L
    var done = false
    while (!done) {
      val before = reader.bytesRead
      reader.readCommand() match {
        case None => done = true
        case Some(command) =>
          if (Replication.isGetAck(command)) {
            // The answer leaves out this GETACK itself, which is still being processed.
            master.send(Resp.bulkArray(Seq("REPLCONF", "ACK", processed.toString)))
          } else if (command.nonEmpty) {
            commands.executeFromMaster(master, command)
          }
          processed += reader.bytesRead - before
      }
    }
  }

  private def send(out: OutputStream, command: String*): Unit = {
    out.write(Resp.bulkArray(command))
    out.flush()
  }
}
