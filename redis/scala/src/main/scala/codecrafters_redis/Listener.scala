package codecrafters_redis

import java.io.{BufferedOutputStream, IOException}
import java.net.{InetSocketAddress, ServerSocket, Socket}

final class Listener(config: Config, commands: Commands) {
  def run(): Unit = {
    val listener = new ServerSocket()
    // The tester restarts us constantly, and this stops "address already in use".
    listener.setReuseAddress(true)
    listener.bind(new InetSocketAddress(config.port))

    config.replicaOf.foreach { replicaOf =>
      val parts = replicaOf.trim.split("\\s+")
      startThread(new ReplicaLink(parts(0), parts(1).toInt, config.port, commands))
    }

    while (true) {
      val socket = listener.accept()
      startThread(() => serve(socket))
    }
  }

  private def serve(socket: Socket): Unit = {
    var client: Client = null
    try {
      socket.setTcpNoDelay(true)
      client = new Client(new BufferedOutputStream(socket.getOutputStream), commands.acl.passwordlessLogin)
      val reader = new RespReader(socket.getInputStream)
      var command = reader.readCommand()
      while (command.isDefined) {
        command.foreach { args =>
          if (args.nonEmpty) {
            val reply = commands.handle(client, args)
            if (reply != null) client.send(reply)
          }
        }
        command = reader.readCommand()
      }
    } catch {
      case _: IOException | _: RuntimeException => // a client vanishing mid-command is routine
    } finally {
      if (client != null) commands.disconnected(client)
      try socket.close()
      catch { case _: IOException => () }
    }
  }

  private def startThread(task: Runnable): Unit = {
    val t = new Thread(task)
    t.setDaemon(true)
    t.start()
  }
}
