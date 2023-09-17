package codecrafters_http_server

import java.io.{BufferedInputStream, BufferedOutputStream, IOException, InputStream, OutputStream}
import java.net.{InetSocketAddress, ServerSocket, Socket, SocketTimeoutException}
import scala.annotation.tailrec
import scala.util.Using

final class Server(routes: Routes):
  import Server.IdleTimeoutMillis

  def serve(port: Int): Unit =
    Using.resource(new ServerSocket()) { serverSocket =>
      // The tester restarts the program often. Without SO_REUSEADDR, binding
      // can fail while the previous run's sockets are still winding down.
      serverSocket.setReuseAddress(true)
      serverSocket.bind(new InetSocketAddress(port))
      println(s"Listening on port $port")
      while true do
        val socket = serverSocket.accept()
        new Thread(() => handleConnection(socket)).start()
    }

  private def handleConnection(socket: Socket): Unit =
    try
      Using.resource(socket) { socket =>
        socket.setSoTimeout(IdleTimeoutMillis)
        val in = new BufferedInputStream(socket.getInputStream)
        val out = new BufferedOutputStream(socket.getOutputStream)
        serveRequests(in, out)
      }
    catch
      case _: SocketTimeoutException => () // idle too long
      case _: IOException            => () // client went away; nobody to tell

  @tailrec
  private def serveRequests(in: InputStream, out: OutputStream): Unit =
    val next =
      try Right(Request.read(in))
      catch case e: Request.BadRequest => Left(e.status)
    next match
      case Left(status) =>
        Response(status).header("Connection", "close").writeTo(out, includeBody = true)
      case Right(None) => () // the client hung up
      case Right(Some(request)) =>
        if respond(request, out) then serveRequests(in, out)

  /** Returns whether to keep the connection open. */
  private def respond(request: Request, out: OutputStream): Boolean =
    val keepAlive = request.keepAlive
    val response =
      try
        val res = routes.handle(request)
        if res.hasBody && Routes.acceptsGzip(request) then res.gzip() else res
      catch
        case e: IOException =>
          System.err.println(s"Error handling ${request.method} ${request.target}: ${e.getMessage}")
          Response(500)
    if !keepAlive then response.header("Connection", "close")
    else if request.version == "HTTP/1.0" then
      response.header("Connection", "keep-alive") // 1.0 clients need to be told it stays open
    response.writeTo(out, includeBody = request.method != "HEAD")
    keepAlive

object Server:
  private val IdleTimeoutMillis = 30_000
