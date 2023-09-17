package codecrafters_http_server

import java.nio.charset.StandardCharsets
import java.nio.file.{Files, InvalidPathException, NoSuchFileException, Path}
import java.util.Locale

/**
 * The endpoints:
 *   GET  /                  200, empty
 *   GET  /echo/{text}       the text back, as text/plain
 *   GET  /user-agent        the User-Agent header back
 *   GET  /files/{name}      a file from the --directory
 *   POST /files/{name}      saves the body as a file in the --directory
 * HEAD works wherever GET does.
 */
final class Routes(directory: Option[Path]):
  private val root = directory.map(_.toAbsolutePath.normalize)

  /** Throws IOException if a file can't be read or written; the server turns that into a 500. */
  def handle(request: Request): Response =
    val path = request.path
    val method = if request.method == "HEAD" then "GET" else request.method
    path match
      case "/"                            => getOnly(method)(Response(200))
      case _ if path.startsWith("/echo/") => getOnly(method)(Response.text(path.stripPrefix("/echo/")))
      case "/user-agent"                  => getOnly(method)(Response.text(request.header("User-Agent").getOrElse("")))
      case _ if path.startsWith("/files/") && root.isDefined =>
        val name = path.stripPrefix("/files/")
        method match
          case "GET"  => readFile(name)
          case "POST" => writeFile(name, request.body)
          case _      => Routes.notAllowed("GET, HEAD, POST")
      case _ => Response(404)

  private def getOnly(method: String)(response: => Response): Response =
    if method == "GET" then response else Routes.notAllowed("GET, HEAD")

  private def readFile(name: String): Response =
    resolve(name).filter(file => Files.isRegularFile(file)) match
      case None => Response(404)
      case Some(file) =>
        try Response(200).body("application/octet-stream", Files.readAllBytes(file))
        catch case _: NoSuchFileException => Response(404) // deleted just now

  private def writeFile(name: String, content: Array[Byte]): Response =
    resolve(name).filterNot(file => Files.isDirectory(file)) match
      case None => Response(403)
      case Some(file) =>
        Files.createDirectories(file.getParent)
        Files.write(file, content)
        Response(201)

  // None for names that would escape the directory, like "../../etc/passwd".
  private def resolve(name: String): Option[Path] =
    for
      dir <- root
      decoded <- Routes.percentDecode(name)
      if decoded.nonEmpty && !decoded.contains('\u0000')
      file <- Routes.resolveIn(dir, decoded)
      if file.startsWith(dir) && file != dir
    yield file

object Routes:
  /** None if the name isn't a valid path on this OS, like "a:b" on Windows. */
  private def resolveIn(dir: Path, name: String): Option[Path] =
    try Some(dir.resolve(name).normalize)
    catch case _: InvalidPathException => None

  private def notAllowed(allowed: String): Response =
    Response(405).header("Allow", allowed)

  // None if an escape is broken. Names without escapes still go through the
  // UTF-8 decode, or a raw "é" would come out as "Ã©".
  private def percentDecode(text: String): Option[String] =
    val out = new Array[Byte](text.length)
    var length = 0
    var i = 0
    while i < text.length do
      val c = text.charAt(i)
      if c == '%' then
        if i + 2 >= text.length then return None
        val high = Character.digit(text.charAt(i + 1), 16)
        val low = Character.digit(text.charAt(i + 2), 16)
        if high < 0 || low < 0 then return None
        out(length) = (high << 4 | low).toByte
        i += 3
      else
        out(length) = c.toByte
        i += 1
      length += 1
    Some(new String(out, 0, length, StandardCharsets.UTF_8))

  // e.g. "deflate, gzip;q=0.8". q=0 means "not this one".
  def acceptsGzip(request: Request): Boolean =
    request.header("Accept-Encoding").exists { accepted =>
      val gzipEntry = accepted
        .split(",")
        .map(_.split(";"))
        .find(_.headOption.exists(_.strip().toLowerCase(Locale.ROOT) == "gzip"))
      gzipEntry.exists { parts =>
        parts.iterator.drop(1).map(_.strip().toLowerCase(Locale.ROOT)).find(_.startsWith("q=")) match
          case None => true
          case Some(q) =>
            try java.lang.Double.parseDouble(q.substring(2)) > 0
            catch case _: NumberFormatException => false
      }
    }
