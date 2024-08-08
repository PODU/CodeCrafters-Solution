package codecrafters_shell

import java.io.{File, IOException, PrintStream}
import java.nio.charset.StandardCharsets
import java.nio.file.{Files, NoSuchFileException, Path, StandardOpenOption}
import scala.collection.mutable.ArrayBuffer
import scala.jdk.CollectionConverters.*

// Caught by the main loop, which does the cleanup.
final class ExitRequest(val status: Int) extends RuntimeException(null, null, false, false)

object PathSearch:
  private def directories: List[String] =
    Option(System.getenv("PATH")).toList.flatMap(_.split(File.pathSeparator)).filter(_.nonEmpty)

  def isExecutableFile(file: File): Boolean = file.isFile && file.canExecute

  def findExecutable(name: String): Option[String] =
    directories.iterator.map(File(_, name)).find(isExecutableFile).map(_.getPath)

  def executablesStartingWith(prefix: String): List[String] =
    directories.flatMap { dir =>
      // listFiles is null for directories that don't exist, which PATH often has.
      Option(File(dir).listFiles((_, name) => name.startsWith(prefix))).toList.flatten
        .filter(isExecutableFile)
        .map(_.getName)
    }

final class History:
  private val entries = ArrayBuffer.empty[String]
  // Entries before this index are already on disk, so `history -a` skips them.
  private var savedCount = 0

  def size: Int = entries.size
  def apply(index: Int): String = entries(index)
  def add(line: String): Unit = entries += line

  def clear(): Unit =
    entries.clear()
    savedCount = 0

  // Numbering is over the whole history, from 1.
  def print(out: PrintStream, limit: Int): Unit =
    for i <- math.max(0, entries.size - limit) until entries.size do
      out.print(f"${i + 1}%5d  ${entries(i)}%s\n")

  def readFrom(file: Path): Unit =
    entries ++= Files.readAllLines(file, StandardCharsets.UTF_8).asScala.filter(_.trim.nonEmpty)

  def writeTo(file: Path): Unit =
    Files.writeString(file, entries.map(_ + "\n").mkString)
    savedCount = entries.size

  def appendUnsavedTo(file: Path): Unit =
    Files.writeString(file, entries.drop(savedCount).map(_ + "\n").mkString,
      StandardOpenOption.CREATE, StandardOpenOption.APPEND)
    savedCount = entries.size

  def loadAtStartup(file: Path): Unit =
    try readFrom(file)
    catch case _: IOException => () // normal on a first run; the file appears on the way out
    savedCount = entries.size

  def appendUnsavedQuietly(file: Path): Unit =
    try appendUnsavedTo(file)
    catch case _: IOException => () // losing this session's history isn't worth a noisy exit

object Builtins:
  val Names: Set[String] = Set("cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type")

final class Builtins(shell: Shell):
  import Builtins.Names

  def run(argv: List[String], out: PrintStream, err: PrintStream): Unit =
    val args = argv.tail
    argv.head match
      case "cd"       => cd(args, err)
      case "complete" => complete(args, out, err)
      case "declare"  => declare(args, out, err)
      case "echo"     => out.print(args.mkString(" ") + "\n")
      case "exit"     => throw ExitRequest(args.headOption.map(_.toIntOption.getOrElse(2)).getOrElse(0))
      case "history"  => history(args, out, err)
      case "jobs"     => shell.jobs.listJobs(out)
      case "pwd"      => out.print(s"${shell.workingDirectory}\n")
      case "type"     => typeOf(args, out, err)
      case other      => throw IllegalArgumentException(other)

  // PATH search, unless the name already has a slash.
  def locate(name: String): Option[String] =
    if !name.contains('/') then PathSearch.findExecutable(name)
    else
      val file = shell.resolvePath(name).toFile
      Option.when(PathSearch.isExecutableFile(file))(file.getPath)

  private def typeOf(names: List[String], out: PrintStream, err: PrintStream): Unit =
    for name <- names do
      if Names.contains(name) then out.print(s"$name is a shell builtin\n")
      else
        locate(name) match
          case Some(location) => out.print(s"$name is $location\n")
          case None           => err.print(s"$name: not found\n")

  private def cd(args: List[String], err: PrintStream): Unit =
    args.headOption.orElse(shell.variable("HOME")) match
      case None => err.print("cd: HOME not set\n")
      case Some(target) =>
        // normalize(), not toRealPath(), so pwd keeps the path the user typed
        // rather than wherever the symlinks lead.
        val dir = shell.resolvePath(target).normalize()
        if Files.isDirectory(dir) then shell.workingDirectory = dir
        else if Files.exists(dir) then err.print(s"cd: $target: Not a directory\n")
        else err.print(s"cd: $target: No such file or directory\n")

  private def history(args: List[String], out: PrintStream, err: PrintStream): Unit =
    val history = shell.history
    args match
      case Nil => history.print(out, Int.MaxValue)
      case option :: rest if Set("-r", "-w", "-a").contains(option) =>
        rest.headOption.orElse(Option(System.getenv("HISTFILE"))) match
          case None => err.print(s"history: $option: needs a file name\n")
          case Some(file) =>
            val path = shell.resolvePath(file)
            try
              option match
                case "-r" => history.readFrom(path)
                case "-w" => history.writeTo(path)
                case _    => history.appendUnsavedTo(path)
            catch
              case _: NoSuchFileException => err.print(s"history: $file: No such file or directory\n")
              case e: IOException         => err.print(s"history: $file: ${e.getMessage}\n")
      case "-c" :: _ => history.clear()
      case option :: _ =>
        option.toIntOption.filter(_ => option.forall(_.isDigit)) match
          case Some(limit) => history.print(out, limit)
          case None        => err.print(s"history: $option: numeric argument required\n")

  private def complete(args: List[String], out: PrintStream, err: PrintStream): Unit =
    val scripts = shell.completionScripts
    val option = args.headOption.getOrElse("-p")
    val names = args.drop(1)
    option match
      case "-C" =>
        if names.size < 2 then err.print("complete: usage: complete -C script name [name ...]\n")
        else names.tail.foreach(name => scripts(name) = names.head)
      case "-r" =>
        if names.isEmpty then scripts.clear()
        names.foreach(scripts.remove)
      case "-p" =>
        for name <- (if names.isEmpty then scripts.keys.toList.sorted else names) do
          scripts.get(name) match
            case Some(script) => out.print(s"complete -C '$script' $name\n")
            case None         => err.print(s"complete: $name: no completion specification\n")
      case _ => err.print(s"complete: $option: invalid option\n")

  private def declare(args: List[String], out: PrintStream, err: PrintStream): Unit =
    val variables = shell.variables
    args match
      case Nil | List("-p") => variables.keys.foreach(describe(_, out, err))
      case "-p" :: names    => names.foreach(describe(_, out, err))
      case assignments =>
        for assignment <- assignments do
          val equals = assignment.indexOf('=')
          val name = if equals < 0 then assignment else assignment.substring(0, equals)
          if !Parser.isValidName(name) then err.print(s"declare: `$assignment': not a valid identifier\n")
          else if equals >= 0 then variables(name) = Some(assignment.substring(equals + 1))
          else if !variables.contains(name) then variables(name) = None // declared, no value yet

  private def describe(name: String, out: PrintStream, err: PrintStream): Unit =
    shell.variables.get(name) match
      case Some(value) =>
        out.print(s"declare -- $name" + value.fold("")(v => "=\"" + escape(v) + "\"") + "\n")
      case None =>
        Option(System.getenv(name)) match
          case Some(value) => out.print(s"declare -x $name=" + "\"" + escape(value) + "\"\n")
          case None        => err.print(s"declare: $name: not found\n")

  private def escape(value: String): String = value.replaceAll("([\\\\\"$`])", "\\\\$1")
