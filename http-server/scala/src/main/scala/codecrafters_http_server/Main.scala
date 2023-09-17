package codecrafters_http_server

import java.io.IOException
import java.nio.file.Path

object Main:
  private val DefaultPort = 4221

  /** ./your_program.sh [--directory <dir>] */
  def main(args: Array[String]): Unit =
    val directory = parseArgs(args.toList)
    // PORT is only for running several servers side by side locally. The tester uses 4221.
    val port = sys.env.get("PORT").map(_.toInt).getOrElse(DefaultPort)
    try Server(Routes(directory)).serve(port)
    catch
      case e: IOException =>
        System.err.println(s"Server stopped: ${e.getMessage}")
        sys.exit(1)

  // If --directory is repeated, the last one wins.
  private def parseArgs(args: List[String]): Option[Path] = args match
    case Nil                          => None
    case "--directory" :: dir :: rest => parseArgs(rest).orElse(Some(Path.of(dir)))
    case _ =>
      System.err.println("usage: ./your_program.sh [--directory <dir>]")
      sys.exit(1)
