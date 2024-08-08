package codecrafters_shell

import java.io.{Closeable, File, FileOutputStream, IOException, InputStream, OutputStream, PrintStream}
import java.lang.ProcessBuilder.Redirect
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.util.concurrent.TimeUnit
import scala.collection.mutable.ArrayBuffer
import scala.jdk.CollectionConverters.*

val NoInput: File = File(if File.separatorChar == '\\' then "NUL" else "/dev/null")

// The last command decides when the pipeline is done. At most one of lastProcess /
// lastWorker is set; neither means it already ran inline. heldOutput is a
// background job's stdout, forwarded by releaseOutput.
final class RunningPipeline(
    processes: List[Process],
    lastProcess: Option[Process],
    lastWorker: Option[Thread],
    heldOutput: Option[InputStream] = None
):
  private val StragglerGraceMillis = 200L

  def isFinished: Boolean = lastProcess match
    case Some(process) => !process.isAlive
    case None          => lastWorker.forall(!_.isAlive)

  def waitUntilFinished(): Unit =
    try
      lastProcess match
        case Some(process) => process.waitFor()
        case None          => lastWorker.foreach(_.join())
      // `tail -f file | head -n 5` would hang if we waited for tail, which only
      // notices head is gone on its next write. The rest get a moment, then stop.
      val deadline = System.currentTimeMillis() + StragglerGraceMillis
      for process <- processes do
        process.waitFor(math.max(0, deadline - System.currentTimeMillis()), TimeUnit.MILLISECONDS)
    catch case _: InterruptedException => Thread.currentThread().interrupt()
    stopStragglers()

  def stopStragglers(): Unit = processes.foreach(_.destroy())

  // Called once the "[n] pid" line is out.
  def releaseOutput(): Unit = heldOutput.foreach { held =>
    val t = Thread(() =>
      try
        val buffer = new Array[Byte](8192)
        var length = held.read(buffer)
        while length >= 0 do
          System.out.write(buffer, 0, length)
          System.out.flush()
          length = held.read(buffer)
      catch case _: IOException => () // the job is gone
      finally held.close()
    )
    t.setDaemon(true)
    t.start()
  }

  // Last program's pid; a builtin-only job reports the shell's.
  def pid: Long = lastProcess.orElse(processes.lastOption).map(_.pid()).getOrElse(ProcessHandle.current().pid())

final class CommandRunner(shell: Shell, builtins: Builtins):
  // In a pipeline each part is really a subshell, so these can't affect the shell.
  private val OnlyMeaningfulInTheShell = Set("cd", "exit")

  // None = wherever the pipeline sends it.
  private final case class Outputs(stdout: Option[File], stderr: Option[File])

  def start(commands: List[Command], background: Boolean): RunningPipeline =
    val count = commands.size
    val outputs = commands.map(openRedirections).toArray
    // Start the programs first, so that everything has a stdin to write to below.
    val processes: Array[Option[Process]] = commands.zipWithIndex.map { (command, i) =>
      outputs(i).filter(_ => isProgram(command)).flatMap { targets =>
        val process = spawn(command, targets, i == 0, i == count - 1, background)
        if process.isEmpty then outputs(i) = None // spawn complained, nothing left to run
        process
      }
    }.toArray

    // Only a lone foreground builtin can touch the shell itself, and it has to run
    // right here on the main thread for exit and cd to work.
    val inline = count == 1 && !background
    var lastWorker: Option[Thread] = None
    var heldOutput: Option[InputStream] = None

    for (command, i) <- commands.zipWithIndex do
      val hasNext = i + 1 < count
      val nextStdin = if hasNext then processes(i + 1).map(_.getOutputStream) else None
      processes(i) match
        case Some(process) =>
          val output = process.getInputStream
          nextStdin match
            case Some(stdin) => daemon(pump(output, stdin))
            // Builtins never read stdin. Closing this makes the writer get SIGPIPE,
            // which is how `ls | type exit` stays quiet.
            case None =>
              if hasNext then closeQuietly(output)
              else if background && outputs(i).exists(_.stdout.isEmpty) then heldOutput = Some(output)
        case None =>
          val targets = outputs(i)
          val sink = nextStdin.orElse(Option.when(hasNext)(OutputStream.nullOutputStream()))
          if inline then runInternally(command, targets, sink, inSubshell = false)
          else
            val worker = daemon(runInternally(command, targets, sink, inSubshell = true))
            if !hasNext then lastWorker = Some(worker)

    RunningPipeline(processes.toList.flatten, processes(count - 1), lastWorker, heldOutput)

  private def isProgram(command: Command): Boolean =
    command.argv.headOption.exists(name => !Builtins.Names.contains(name) && builtins.locate(name).isDefined)

  private def spawn(command: Command, outputs: Outputs, first: Boolean, last: Boolean, background: Boolean): Option[Process] =
    val stdin =
      if !first then Redirect.PIPE
      else if background then Redirect.from(NoInput)
      else Redirect.INHERIT
    // A background job's output goes through us, so it can't beat its "[n] pid" line:
    // the JDK only returns from start() well after the program has begun to run.
    val stdout = outputs.stdout.map(Redirect.appendTo).getOrElse(if last && !background then Redirect.INHERIT else Redirect.PIPE)
    val stderr = outputs.stderr.map(Redirect.appendTo).getOrElse(Redirect.INHERIT)
    try
      // argv[0] stays as typed: the JDK searches PATH with it, and the program sees
      // its own short name just like under a real shell.
      Some(ProcessBuilder(command.argv.asJava)
        .directory(shell.workingDirectory.toFile)
        .redirectInput(stdin)
        .redirectOutput(stdout)
        .redirectError(stderr)
        .start())
    catch
      case e: IOException =>
        System.err.print(s"${command.argv.head}: ${e.getMessage}\n")
        None

  // Create/truncate every target up front like a real shell; after that everything
  // appends, so `cmd > f 2> f` doesn't clobber itself. None (after an error) on failure.
  private def openRedirections(command: Command): Option[Outputs] =
    command.redirections.foldLeft(Option(Outputs(None, None))) { (soFar, redirection) =>
      soFar.flatMap { outputs =>
        val file = shell.resolvePath(redirection.target).toFile
        try
          FileOutputStream(file, redirection.append).close()
          Some(if redirection.fd == 2 then outputs.copy(stderr = Some(file)) else outputs.copy(stdout = Some(file)))
        catch
          case _: IOException =>
            System.err.print(s"${redirection.target}: ${describeOpenFailure(file)}\n")
            None
      }
    }

  private def describeOpenFailure(file: File): String =
    if file.isDirectory then "Is a directory"
    else
      val parent = file.getAbsoluteFile.getParentFile
      if parent != null && Files.isDirectory(parent.toPath) then "Permission denied" else "No such file or directory"

  // Builtins, plus "command not found", which honours 2> as well.
  private def runInternally(command: Command, outputs: Option[Outputs], sink: Option[OutputStream], inSubshell: Boolean): Unit =
    (outputs, command.argv) match
      case (Some(targets), name :: _) =>
        val opened = ArrayBuffer.empty[PrintStream]
        def openForAppend(file: File): PrintStream =
          val stream = PrintStream(FileOutputStream(file, true), true, StandardCharsets.UTF_8)
          opened += stream
          stream
        try
          val out = targets.stdout.map(openForAppend)
            .orElse(sink.map(s => PrintStream(s, true, StandardCharsets.UTF_8)))
            .getOrElse(System.out)
          val err = targets.stderr.map(openForAppend).getOrElse(System.err)
          if !Builtins.Names.contains(name) then err.print(s"$name: command not found\n")
          else if !(inSubshell && OnlyMeaningfulInTheShell.contains(name)) then builtins.run(command.argv, out, err)
          if out ne System.out then out.flush()
        catch case e: IOException => System.err.print(s"$name: ${e.getMessage}\n")
        finally
          opened.foreach(_.close())
          sink.foreach(closeQuietly)
      case _ => sink.foreach(closeQuietly)

  // Flush per read: `tail -f | head` can't wait for a full buffer.
  private def pump(from: InputStream, to: OutputStream): Unit =
    try
      val buffer = new Array[Byte](8192)
      var length = from.read(buffer)
      while length >= 0 do
        to.write(buffer, 0, length)
        to.flush()
        length = from.read(buffer)
    catch case _: IOException => () // the reader has gone away; closing gives the writer SIGPIPE
    finally
      closeQuietly(from)
      closeQuietly(to)

  private def daemon(task: => Unit): Thread =
    val t = Thread(() => task)
    t.setDaemon(true)
    t.start()
    t

  private def closeQuietly(closeable: Closeable): Unit =
    try closeable.close()
    catch case _: IOException => () // nothing useful to do about a failed close

final class JobTable:
  private final case class Job(number: Int, pipeline: RunningPipeline, command: String)

  private val jobs = ArrayBuffer.empty[Job]

  // One above the highest in use, so numbers get reused as jobs finish.
  def add(pipeline: RunningPipeline, command: String): Int = synchronized {
    val number = jobs.lastOption.map(_.number).getOrElse(0) + 1
    jobs += Job(number, pipeline, command)
    number
  }

  def listJobs(out: PrintStream): Unit = report(out, includeRunning = true)

  // Before each prompt.
  def reportFinishedJobs(out: PrintStream): Unit = report(out, includeRunning = false)

  private def report(out: PrintStream, includeRunning: Boolean): Unit = synchronized {
    val finished = ArrayBuffer.empty[Job]
    for (job, i) <- jobs.zipWithIndex do
      val marker = jobs.size - 1 - i match
        case 0 => '+'
        case 1 => '-'
        case _ => ' '
      if job.pipeline.isFinished then
        out.print(f"[${job.number}%d]$marker%c  ${"Done"}%-24s${job.command}%s\n")
        finished += job
      else if includeRunning then
        out.print(f"[${job.number}%d]$marker%c  ${"Running"}%-24s${job.command + " &"}%s\n")
    finished.foreach(_.pipeline.stopStragglers())
    jobs --= finished
  }
