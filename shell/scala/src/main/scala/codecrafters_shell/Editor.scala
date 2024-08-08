package codecrafters_shell

import java.io.{File, FileDescriptor, FileInputStream, IOException}
import java.lang.ProcessBuilder.Redirect
import java.nio.charset.StandardCharsets
import scala.jdk.CollectionConverters.*

// The JVM has no raw-mode API, so shell out to stty. Normal settings are restored
// while a command runs, or it would inherit our raw terminal.
final class Terminal:
  private val stty = List("/bin/stty", "/usr/bin/stty").find(File(_).canExecute).getOrElse("stty")
  private val originalSettings = runStty("-g")
  @volatile private var raw = false

  if isInteractive then Runtime.getRuntime.addShutdownHook(Thread(() => leaveRawMode()))

  // stty -g fails when stdin is a pipe or file.
  def isInteractive: Boolean = originalSettings.isDefined

  def enterRawMode(): Unit =
    // -isig hands us Ctrl-C as a plain byte, so it can clear the line while editing.
    runStty("-icanon", "-echo", "-isig", "min", "1", "time", "0")
    raw = true

  def leaveRawMode(): Unit =
    if raw then
      originalSettings.foreach(settings => runStty(settings))
      raw = false

  // stty acts on its stdin, so it inherits ours.
  private def runStty(args: String*): Option[String] =
    try
      val process = ProcessBuilder((stty +: args).asJava)
        .redirectInput(Redirect.INHERIT)
        .redirectError(Redirect.DISCARD)
        .start()
      val output = String(process.getInputStream.readAllBytes(), StandardCharsets.UTF_8).trim
      Option.when(process.waitFor() == 0)(output)
    catch
      case _: IOException => None
      case _: InterruptedException =>
        Thread.currentThread().interrupt()
        None

// Poor man's readline: editing, cursor keys, history, TAB completion.
final class LineEditor(terminal: Terminal, history: History, completer: Completer):
  private val Bell = "\u0007"
  private val ClearLine = "\r\u001b[K"
  private val CtrlA = 1
  private val CtrlC = 3
  private val CtrlD = 4
  private val CtrlE = 5
  private val Backspace = 8
  private val Tab = 9
  private val Newline = 10
  private val Return = 13
  private val CtrlU = 21
  private val Escape = 27
  private val Delete = 127

  // Unbuffered on purpose: System.in could swallow input meant for the next program.
  private val input = FileInputStream(FileDescriptor.in)

  private val line = new StringBuilder
  private var prompt = ""
  private var cursor = 0

  private def write(text: String): Unit = System.out.print(text)
  private def moveLeft(columns: Int): String = if columns == 0 then "" else s"\u001b[${columns}D"

  // None at EOF. Works without a terminal too.
  def readLine(prompt: String): Option[String] =
    val interactive = terminal.isInteractive
    // Raw before the prompt, so early keystrokes aren't echoed by the tty.
    if interactive then terminal.enterRawMode()
    try
      write(prompt)
      edit(prompt)
    finally if interactive then terminal.leaveRawMode()

  private def edit(prompt: String): Option[String] =
    this.prompt = prompt
    line.clear()
    cursor = 0
    var position = history.size
    var unfinished = ""
    var previousWasTab = false
    var result: Option[Option[String]] = None

    while result.isEmpty do
      val key = input.read()
      key match
        case -1 => result = Some(Option.when(line.nonEmpty)(line.toString))
        case Newline | Return =>
          write("\n")
          result = Some(Some(line.toString))
        case Tab => complete(previousWasTab)
        case Backspace | Delete => deleteBeforeCursor()
        case Escape =>
          // A lone ESC press has nothing after it. Blocking here would eat the next key.
          if input.available() > 0 && input.read() == '[' then
            input.read().toChar match
              case 'A' =>
                if position > 0 then
                  if position == history.size then unfinished = line.toString
                  position -= 1
                  replaceLine(history(position))
              case 'B' =>
                if position < history.size then
                  position += 1
                  replaceLine(if position == history.size then unfinished else history(position))
              case 'C' => moveCursorTo(math.min(cursor + 1, line.length))
              case 'D' => moveCursorTo(math.max(cursor - 1, 0))
              case 'H' => moveCursorTo(0)
              case 'F' => moveCursorTo(line.length)
              case '3' =>
                input.read() // the ~ that ends the Delete key's sequence
                deleteAtCursor()
              case _ => ()
        case CtrlA => moveCursorTo(0)
        case CtrlE => moveCursorTo(line.length)
        case CtrlU =>
          line.delete(0, cursor)
          cursor = 0
          redraw()
        case CtrlC =>
          write(s"^C\n$prompt")
          line.clear()
          cursor = 0
          position = history.size
          unfinished = ""
        case CtrlD =>
          if line.isEmpty then
            write("\n")
            result = Some(None)
          else deleteAtCursor()
        case _ => if key >= 0x20 then insert(readCharacter(key))
      previousWasTab = key == Tab
    result.flatten

  // UTF-8: the lead byte says how many continuation bytes follow.
  private def readCharacter(firstByte: Int): String =
    val extraBytes = if firstByte >= 0xf0 then 3 else if firstByte >= 0xe0 then 2 else if firstByte >= 0xc0 then 1 else 0
    val bytes = new Array[Byte](extraBytes + 1)
    bytes(0) = firstByte.toByte
    for i <- 1 to extraBytes do bytes(i) = input.read().toByte
    String(bytes, StandardCharsets.UTF_8)

  private def complete(secondTabInARow: Boolean): Unit =
    val completion = completer.complete(line.toString, cursor)
    completion.replacement match
      case Some(replacement) =>
        line.replace(completion.wordStart, cursor, replacement)
        cursor = completion.wordStart + replacement.length
        redraw()
      case None if secondTabInARow && completion.choices.nonEmpty =>
        write("\n" + completion.choices.mkString("  ") + "\n")
        redraw()
      case None => write(Bell)

  private def insert(text: String): Unit =
    line.insert(cursor, text)
    cursor += text.length
    val rest = line.substring(cursor)
    write(text + rest + moveLeft(rest.length))

  private def deleteBeforeCursor(): Unit =
    if cursor > 0 then
      cursor -= 1
      line.deleteCharAt(cursor)
      val rest = line.substring(cursor)
      write("\b" + rest + " " + moveLeft(rest.length + 1))

  private def deleteAtCursor(): Unit =
    if cursor < line.length then
      line.deleteCharAt(cursor)
      val rest = line.substring(cursor)
      write(rest + " " + moveLeft(rest.length + 1))

  private def moveCursorTo(position: Int): Unit =
    if position < cursor then write(moveLeft(cursor - position))
    else if position > cursor then write(s"\u001b[${position - cursor}C")
    cursor = position

  private def replaceLine(text: String): Unit =
    line.clear()
    line ++= text
    cursor = line.length
    redraw()

  private def redraw(): Unit = write(ClearLine + prompt + line.toString + moveLeft(line.length - cursor))
