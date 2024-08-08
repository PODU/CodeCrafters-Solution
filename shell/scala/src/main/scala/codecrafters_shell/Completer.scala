package codecrafters_shell

import java.io.{File, IOException}
import java.lang.ProcessBuilder.Redirect
import java.nio.charset.StandardCharsets
import scala.collection.immutable.TreeMap
import scala.collection.mutable.ArrayBuffer

// replacement replaces line[wordStart, cursor); None means nothing to insert,
// in which case choices lists the options (empty if nothing matched).
final case class Completion(wordStart: Int, replacement: Option[String], choices: List[String])

// Honours quotes and escapes while finding the word under the cursor.
final class WordUnderCursor(beforeCursor: String):
  val earlierWords: ArrayBuffer[String] = ArrayBuffer.empty
  var start = 0
  var afterRedirection = false
  val text: String =
    val current = new StringBuilder
    var quote: Option[Char] = None
    var i = 0
    while i < beforeCursor.length do
      val c = beforeCursor(i)
      val hasNext = i + 1 < beforeCursor.length
      quote match
        case Some('\'') =>
          if c == '\'' then quote = None else current += c
        case Some(_) =>
          if c == '"' then quote = None
          else if c == '\\' && hasNext && "\"\\$`".contains(beforeCursor(i + 1)) then
            i += 1
            current += beforeCursor(i)
          else current += c
        case None =>
          if c == '\'' || c == '"' then quote = Some(c)
          else if c == '\\' && hasNext then
            i += 1
            current += beforeCursor(i)
          else if c.isWhitespace then finishWord(current, i + 1)
          else if c == '|' || c == '&' then
            finishWord(current, i + 1)
            earlierWords.clear() // a new command starts after this
            afterRedirection = false
          else if c == '>' then
            finishWord(current, i + 1)
            afterRedirection = true
          else current += c
      i += 1
    current.toString

  private def finishWord(current: StringBuilder, nextWordStart: Int): Unit =
    if current.nonEmpty then
      if !afterRedirection then earlierWords += current.toString
      afterRedirection = false
      current.clear()
    start = nextWordStart

  def inCommandPosition: Boolean = earlierWords.isEmpty && !afterRedirection
  def command: String = earlierWords.headOption.getOrElse("")
  def previous: String = earlierWords.lastOption.getOrElse("")

// Decides what TAB does; the line editor handles display.
final class Completer(shell: Shell):
  private val CharsToEscape = " \t'\"\\$&|<>;()*?#`!"

  def complete(line: String, cursor: Int): Completion =
    val word = WordUnderCursor(line.substring(0, cursor))
    if word.inCommandPosition && !word.text.contains('/') then
      val names = PathSearch.executablesStartingWith(word.text) ++ Builtins.Names.filter(_.startsWith(word.text))
      choose(word, "", TreeMap.from(names.map(_ -> false)), escape = true)
    else
      val script = if word.afterRedirection then None else shell.completionScripts.get(word.command)
      script.filter(_ => !word.inCommandPosition) match
        case Some(path) =>
          val candidates = runScript(path, word, line, cursor).filter(_.trim.nonEmpty)
          // Scripts answer with exact text, so it goes in as is, with no escaping.
          choose(word, "", TreeMap.from(candidates.map(_ -> false)), escape = false)
        case None => completeFilename(word)

  private def completeFilename(word: WordUnderCursor): Completion =
    val slash = word.text.lastIndexOf('/')
    val directoryPart = word.text.substring(0, slash + 1)
    val prefix = word.text.substring(slash + 1)
    val directory = shell.variable("HOME") match
      case Some(home) if directoryPart.startsWith("~/") => File(home, directoryPart.substring(2))
      case _                                           => shell.resolvePath(directoryPart).toFile
    val entries = Option(directory.listFiles((_, name) => name.startsWith(prefix))).toList.flatten
    choose(word, directoryPart, TreeMap.from(entries.map(f => f.getName -> f.isDirectory)), escape = true)

  private def runScript(script: String, word: WordUnderCursor, line: String, cursor: Int): List[String] =
    // bash's calling convention: the command, the word being completed and the word
    // before it. For `git <TAB>`, that word before it is `git` itself.
    val builder = ProcessBuilder(script, word.command, word.text, word.previous)
      .directory(shell.workingDirectory.toFile)
      .redirectInput(Redirect.from(NoInput))
      .redirectError(Redirect.DISCARD)
    builder.environment().put("COMP_LINE", line)
    builder.environment().put("COMP_POINT", line.substring(0, cursor).getBytes(StandardCharsets.UTF_8).length.toString)
    try
      val process = builder.start()
      val output = String(process.getInputStream.readAllBytes(), StandardCharsets.UTF_8)
      process.waitFor()
      output.linesIterator.toList
    catch case _: IOException => Nil // a broken script is the same as having no suggestions

  // One match: complete it fully. Several: extend to their common prefix, or else
  // list them. candidates maps name -> isDirectory.
  private def choose(word: WordUnderCursor, directoryPart: String, candidates: TreeMap[String, Boolean], escape: Boolean): Completion =
    if candidates.isEmpty then Completion(word.start, None, Nil)
    else if candidates.size == 1 then
      val (name, isDirectory) = candidates.head
      Completion(word.start, Some(render(directoryPart + name, escape) + (if isDirectory then "/" else " ")), Nil)
    else
      val typed = word.text.substring(directoryPart.length)
      // In sorted order the first and last differ the most, so what they share,
      // everything in between shares too.
      val (first, last) = (candidates.head._1, candidates.last._1)
      val common = first.zip(last).takeWhile((a, b) => a == b).map(_._1).mkString
      if common.length > typed.length && common.startsWith(typed) then
        Completion(word.start, Some(render(directoryPart + common, escape)), Nil)
      else
        Completion(word.start, None, candidates.toList.map((name, isDirectory) => if isDirectory then name + "/" else name))

  private def render(text: String, escape: Boolean): String =
    if !escape then text else text.flatMap(c => if CharsToEscape.contains(c) then s"\\$c" else c.toString)
