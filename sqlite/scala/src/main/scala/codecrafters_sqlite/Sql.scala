package codecrafters_sqlite

import java.util.Locale
import scala.annotation.tailrec
import scala.collection.mutable.ArrayBuffer

// SELECT ... FROM ... WHERE ... LIMIT, plus enough CREATE TABLE / CREATE INDEX
// to read the schema.
final class Sql private (sql: String):
  import Sql.*

  private val tokens = tokenize(sql)
  private var position = 0

  private def select(): Select =
    expect("SELECT")
    val columns = ArrayBuffer(resultColumn())
    while accept(",") do columns += resultColumn()
    expect("FROM")
    val table = name()

    val where = if accept("WHERE") then Some(expression()) else None
    val limit = if accept("LIMIT") then Some(expectKind(Kind.Number).text.toLong) else None
    Select(columns.toList, table, where, limit)

  private def resultColumn(): Expr =
    if accept("*") then Expr.Star
    else if peek.is("COUNT") && tokens(position + 1).is("(") then
      position += 2
      expect("*")
      expect(")")
      Expr.CountStar
    else
      val column = expression()
      if accept("AS") then name() // aliases don't show up in the output, so there's nothing to keep
      column

  // Loosest first: OR, AND, comparisons.
  private def expression(): Expr =
    var left = and()
    while accept("OR") do left = Expr.Binary("OR", left, and())
    left

  private def and(): Expr =
    var left = comparison()
    while accept("AND") do left = Expr.Binary("AND", left, comparison())
    left

  private def comparison(): Expr =
    val left = primary()
    ComparisonOperators.find(accept) match
      case Some(operator) =>
        val normalized = operator match
          case "==" => "="
          case "<>" => "!="
          case _    => operator
        Expr.Binary(normalized, left, primary())
      case None => left

  private def primary(): Expr =
    val token = peek
    if accept("(") then
      val inner = expression()
      expect(")")
      inner
    else if accept("-") then Expr.Literal(negate(number(expectKind(Kind.Number).text)))
    else if token.kind == Kind.Text then
      position += 1
      Expr.Literal(token.text)
    else if token.kind == Kind.Number then
      position += 1
      Expr.Literal(number(token.text))
    else if accept("NULL") then Expr.Literal(null)
    else
      val column = name()
      // table.column: there's only ever one table, so drop its name
      Expr.Column(if accept(".") then name() else column)

  // Constraints are skipped, except to spot the INTEGER PRIMARY KEY.
  private def createTable(): CreateTable =
    expect("CREATE")
    if !accept("TEMP") then accept("TEMPORARY")
    expect("TABLE")
    skipIfNotExists()
    val tableName = qualifiedName()
    expect("(")

    val columns = ArrayBuffer.empty[String]
    val types = ArrayBuffer.empty[String]
    var rowidAlias = Option.empty[Int]
    val integerColumns = ArrayBuffer.empty[String]
    while
      val definition = definitionTokens()
      val first = definition.head
      if TableConstraints.exists(first.is) then
        // A table constraint. PRIMARY KEY (x) makes x the rowid, if x is an INTEGER column.
        if first.is("PRIMARY") && definition.size == 5 && integerColumns.contains(definition(3).text) then
          rowidAlias = Some(columns.indexOf(definition(3).text))
      else
        columns += first.text
        types += declaredType(definition)
        val integerType = definition.size > 1 && definition(1).is("INTEGER")
        if integerType then integerColumns += first.text
        for i <- 1 until definition.size - 1 do
          if integerType && definition(i).is("PRIMARY") && definition(i + 1).is("KEY")
            && !(i + 2 < definition.size && definition(i + 2).is("DESC"))
          then rowidAlias = Some(columns.size - 1)
      accept(",")
    do ()
    CreateTable(tableName, columns.toVector, types.toVector, rowidAlias)

  // One column or constraint definition, up to the comma or bracket ending it.
  private def definitionTokens(): Vector[Token] =
    @tailrec
    def loop(definition: Vector[Token], depth: Int): Vector[Token] =
      val token = peek
      if token.kind == Kind.End then throw new IllegalArgumentException("CREATE TABLE ended early")
      if depth == 0 && (token.is(",") || token.is(")")) then
        if definition.isEmpty then throw new IllegalArgumentException("empty column definition")
        definition
      else
        position += 1
        val nextDepth =
          if token.is("(") then depth + 1
          else if token.is(")") then depth - 1
          else depth
        loop(definition :+ token, nextDepth)
    loop(Vector.empty, 0)

  /** CREATE [UNIQUE] INDEX [IF NOT EXISTS] name ON table (column [COLLATE x] [ASC|DESC], ...) */
  private def createIndex(): CreateIndex =
    expect("CREATE")
    accept("UNIQUE")
    expect("INDEX")
    skipIfNotExists()
    val indexName = qualifiedName()
    expect("ON")
    val table = name()
    expect("(")
    val columns = ArrayBuffer.empty[String]
    while
      columns += name()
      if accept("COLLATE") then name()
      if !accept("ASC") then accept("DESC")
      accept(",")
    do ()
    expect(")")
    CreateIndex(indexName, table, columns.toList, partial = accept("WHERE"))

  private def skipIfNotExists(): Unit =
    if accept("IF") then
      expect("NOT")
      expect("EXISTS")

  // main.apples -> apples
  private def qualifiedName(): String =
    val first = name()
    if accept(".") then name() else first

  private def peek: Token = tokens(position)

  private def accept(text: String): Boolean =
    if peek.is(text) then
      position += 1
      true
    else false

  private def expect(text: String): Unit =
    if !accept(text) then throw error(s"expected ${text.toUpperCase(Locale.ROOT)}")

  private def expectKind(kind: Kind): Token =
    val token = peek
    if token.kind != kind then throw error(s"expected a ${kind.toString.toLowerCase(Locale.ROOT)}")
    position += 1
    token

  private def name(): String =
    val token = peek
    if !token.isName && token.kind != Kind.Text then throw error("expected a name")
    position += 1
    token.text

  private def finish(): Unit =
    accept(";")
    if peek.kind != Kind.End then throw error("unexpected text")

  private def error(message: String): IllegalArgumentException =
    val near = if peek.kind == Kind.End then "the end" else s"\"${peek.text}\""
    new IllegalArgumentException(s"$message near $near")

object Sql:
  enum Expr:
    case Column(name: String)
    case Literal(value: Value)
    case Binary(operator: String, left: Expr, right: Expr)
    case CountStar
    case Star

  final case class Select(columns: List[Expr], table: String, where: Option[Expr], limit: Option[Long])

  /**
   * The columns of a table, in the order they're stored, with their declared
   * types ("" if none). rowidAlias is the INTEGER PRIMARY KEY column, if any.
   * That column is stored as NULL, because its real value is the rowid.
   */
  final case class CreateTable(name: String, columns: Vector[String], types: Vector[String], rowidAlias: Option[Int]):
    /**
     * SQLite stores a whole-number REAL as an integer to save space, and
     * turns it back into a REAL when reading. A column has REAL affinity
     * when its type mentions REAL, FLOA or DOUB, and not INT.
     * https://www.sqlite.org/datatype3.html#determination_of_column_affinity
     */
    def isReal(column: Int): Boolean =
      val declared = types(column).toUpperCase(Locale.ROOT)
      if List("INT", "CHAR", "CLOB", "TEXT", "BLOB").exists(word => declared.contains(word)) then false
      else List("REAL", "FLOA", "DOUB").exists(word => declared.contains(word))

  /** partial means the index has a WHERE clause of its own, so it only covers some rows. */
  final case class CreateIndex(name: String, table: String, columns: List[String], partial: Boolean)

  def parseSelect(sql: String): Select =
    val p = new Sql(sql)
    val select = p.select()
    p.finish()
    select

  def parseCreateTable(sql: String): CreateTable = new Sql(sql).createTable()

  def parseCreateIndex(sql: String): CreateIndex = new Sql(sql).createIndex()

  // Word: keyword or bare name. Quoted: name in "", `` or []. Text: a '' string.
  private enum Kind:
    case Word, Quoted, Text, Number, Symbol, End

  private final case class Token(kind: Kind, text: String):
    def is(keyword: String): Boolean =
      (kind == Kind.Word || kind == Kind.Symbol) && text.equalsIgnoreCase(keyword)

    def isName: Boolean = kind == Kind.Word || kind == Kind.Quoted

  private val ComparisonOperators = List("=", "==", "!=", "<>", "<=", ">=", "<", ">")
  private val TwoCharSymbols = Set("<=", ">=", "<>", "!=", "==")
  private val TableConstraints = List("CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN")
  private val ColumnConstraints = List(
    "CONSTRAINT", "PRIMARY", "NOT", "NULL", "UNIQUE", "CHECK", "DEFAULT",
    "COLLATE", "REFERENCES", "GENERATED", "AS"
  )

  // Everything between the column name and its first constraint, e.g. "VARCHAR ( 20 )".
  private def declaredType(definition: Vector[Token]): String =
    definition.drop(1)
      .takeWhile(token => !ColumnConstraints.exists(token.is))
      .map(_.text)
      .mkString(" ")

  private def tokenize(sql: String): Vector[Token] =
    val tokens = Vector.newBuilder[Token]
    var i = 0
    while i < sql.length do
      val c = sql.charAt(i)
      if c.isWhitespace then i += 1
      else if sql.startsWith("--", i) then
        val end = sql.indexOf('\n', i)
        i = if end < 0 then sql.length else end
      else if c == '\'' || c == '"' || c == '`' || c == '[' then
        val close = if c == '[' then ']' else c
        val text = new StringBuilder
        i += 1
        var closed = false
        while !closed do
          if i >= sql.length then throw new IllegalArgumentException(s"unterminated $c in: $sql")
          val d = sql.charAt(i)
          i += 1
          if d != close then text += d
          // A doubled quote stands for one quote character.
          else if close != ']' && i < sql.length && sql.charAt(i) == close then
            text += close
            i += 1
          else closed = true
        tokens += Token(if c == '\'' then Kind.Text else Kind.Quoted, text.toString)
      else if c.isDigit || (c == '.' && i + 1 < sql.length && sql.charAt(i + 1).isDigit) then
        val start = i
        while i < sql.length && (sql.charAt(i).isLetterOrDigit || sql.charAt(i) == '.') do i += 1
        tokens += Token(Kind.Number, sql.substring(start, i))
      else if c.isLetter || c == '_' then
        val start = i
        while i < sql.length && (sql.charAt(i).isLetterOrDigit || sql.charAt(i) == '_' || sql.charAt(i) == '$') do
          i += 1
        tokens += Token(Kind.Word, sql.substring(start, i))
      else
        val two = if i + 1 < sql.length then sql.substring(i, i + 2) else ""
        if TwoCharSymbols.contains(two) then
          tokens += Token(Kind.Symbol, two)
          i += 2
        else
          tokens += Token(Kind.Symbol, c.toString)
          i += 1
    tokens += Token(Kind.End, "")
    tokens.result()

  private def number(text: String): Long | Double =
    try java.lang.Long.parseLong(text)
    catch case _: NumberFormatException => java.lang.Double.parseDouble(text)

  private def negate(number: Long | Double): Long | Double = number match
    case l: Long   => -l
    case d: Double => -d
