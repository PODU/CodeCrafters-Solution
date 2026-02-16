package codecrafters_kafka

import java.nio.file.{Files, Path}
import java.util.Properties
import scala.util.Using

object Main:
  private val Port = 9092
  private val DefaultLogDirectory = "/tmp/kraft-combined-logs"

  def main(args: Array[String]): Unit =
    val logDirectory = args.headOption.map(p => logDirectoryFrom(Path.of(p))).getOrElse(Path.of(DefaultLogDirectory))
    Broker(Port, logDirectory).run()

  // log.dirs from server.properties, like a real broker.
  private def logDirectoryFrom(propertiesFile: Path): Path =
    val properties = Properties()
    if Files.isRegularFile(propertiesFile) then
      Using.resource(Files.newBufferedReader(propertiesFile))(properties.load)
    // log.dirs may be a list; we only use the first.
    val dirs = properties.getProperty("log.dirs", DefaultLogDirectory)
    Path.of(dirs.split(",").head.trim)
