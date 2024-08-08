package codecrafters_shell

import java.io.{FileDescriptor, FileOutputStream, IOException, PrintStream}
import java.nio.charset.StandardCharsets
import java.nio.file.Path
import scala.collection.mutable

final class Shell:
  private val Prompt = "$ "

  val history = History()
  val jobs = JobTable()
  val variables: mutable.TreeMap[String, Option[String]] = mutable.TreeMap.empty // None: declared, no value
  val completionScripts: mutable.HashMap[String, String] = mutable.HashMap.empty

  // A JVM can't chdir, so the working directory is just a value we keep and hand to
  // every child process and every relative path we open.
  var workingDirectory: Path = Path.of("").toAbsolutePath

  private val builtins = Builtins(this)
  private val runner = CommandRunner(this, builtins)
  private val editor = LineEditor(Terminal(), history, Completer(this))

  def run(): Int =
    val historyFile = Option(System.getenv("HISTFILE"))
    historyFile.foreach(file => history.loadAtStartup(resolvePath(file)))

    val exitStatus =
      try
        var line = readNext()
        while line.isDefined do
          line.filter(_.trim.nonEmpty).foreach { text =>
            history.add(text)
            execute(text)
          }
          line = readNext()
        0
      catch
        case exit: ExitRequest => exit.status
        case e: IOException =>
          System.err.print(s"shell: lost the terminal: ${e.getMessage}\n")
          1

    historyFile.foreach(file => history.appendUnsavedQuietly(resolvePath(file)))
    exitStatus

  private def readNext(): Option[String] =
    jobs.reportFinishedJobs(System.out)
    editor.readLine(Prompt)

  private def execute(line: String): Unit =
    val parsed =
      try Some(Parser.parse(line, variable))
      catch
        case e: ShellSyntaxError =>
          System.err.print(s"${e.getMessage}\n")
          None
    parsed.filter(_.commands.nonEmpty).foreach { parsed =>
      val pipeline = runner.start(parsed.commands, parsed.background)
      if parsed.background then
        val number = jobs.add(pipeline, line.trim.stripSuffix("&").trim)
        System.out.print(s"[$number] ${pipeline.pid}\n")
        pipeline.releaseOutput()
      else pipeline.waitUntilFinished()
    }

  // Shell variables first, then the environment.
  def variable(name: String): Option[String] = variables.get(name).flatten.orElse(Option(System.getenv(name)))

  def resolvePath(path: String): Path = workingDirectory.resolve(path)

@main def main(): Unit =
  // Default System.out buffers, which breaks a prompt with no trailing newline.
  System.setOut(PrintStream(FileOutputStream(FileDescriptor.out), true, StandardCharsets.UTF_8))
  System.setErr(PrintStream(FileOutputStream(FileDescriptor.err), true, StandardCharsets.UTF_8))

  // Ctrl-C hits the whole foreground process group, us included. Only the child should die.
  sun.misc.Signal.handle(sun.misc.Signal("INT"), _ => ())

  System.exit(Shell().run())
