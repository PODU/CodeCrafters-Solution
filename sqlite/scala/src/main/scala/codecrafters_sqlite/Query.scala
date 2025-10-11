package codecrafters_sqlite

import java.io.PrintStream
import java.util.Locale
import scala.collection.mutable.ArrayBuffer

import Database.SchemaEntry
import Sql.{CreateTable, Expr}

final class Query(database: Database):
  import Query.*

  private val btree = BTree(database)

  def run(select: Sql.Select, out: PrintStream): Unit =
    val schema = database.schema()
    val table = schema
      .find(entry => entry.kind == "table" && entry.tableName.equalsIgnoreCase(select.table))
      .getOrElse(throw QueryException(s"no such table: ${select.table}"))
    val definition = Sql.parseCreateTable(table.sql.getOrElse(""))

    val columns = expandStar(select.columns, definition)
    columns.foreach(checkColumns(_, definition))
    select.where.foreach(checkColumns(_, definition))

    // COUNT(*) on its own: no need to look at the rows themselves.
    val counting = columns.contains(Expr.CountStar)
    if counting && columns.size > 1 then throw QueryException("COUNT(*) can't be mixed with other columns here")
    if counting && select.where.isEmpty then
      out.print(s"${btree.countRows(table.rootPage)}\n")
      return

    var count = 0L
    val limit = select.limit.getOrElse(Long.MaxValue)
    val output = new StringBuilder
    forEachCandidate(schema, table, select.where) { (rowid, payload) =>
      if count < limit then
        val row = Row(rowid, Records.decode(payload, database.textEncoding), definition)
        if select.where.forall(where => isTrue(evaluate(where, row))) then
          count += 1
          if !counting then
            output.append(columns.map(column => Values.format(evaluate(column, row))).mkString("|"))
            output.append('\n')
    }
    out.print(if counting then s"$count\n" else output.toString)

  // If an index covers a column the WHERE pins to one value, only visit the rows
  // it points at; otherwise scan the whole table.
  private def forEachCandidate(schema: List[SchemaEntry], table: SchemaEntry, where: Option[Expr])(
      visit: (Long, Array[Byte]) => Unit): Unit =
    val search = schema.iterator
      // Indexes without SQL are SQLite's own, for UNIQUE constraints.
      .filter(entry => entry.kind == "index" && entry.tableName.equalsIgnoreCase(table.tableName))
      .flatMap(entry => entry.sql.flatMap(parseIndex).map(index => (entry, index)))
      .flatMap { (entry, index) =>
        val key = if index.partial then None else where.flatMap(equalityKey(_, index.columns.head))
        key.map(key => (entry.rootPage, key))
      }
      .nextOption()

    search match
      case Some((indexRoot, key)) =>
        val rowids = ArrayBuffer.empty[Long]
        btree.searchIndex(indexRoot, key, rowid => rowids += rowid)
        for
          rowid <- rowids
          payload <- btree.findRow(table.rootPage, rowid)
        do visit(rowid, payload)
      case None => btree.scanTable(table.rootPage, visit)

object Query:
  final class QueryException(message: String) extends Exception(message)

  private def parseIndex(sql: String): Option[Sql.CreateIndex] =
    try Some(Sql.parseCreateIndex(sql))
    catch case _: IllegalArgumentException => None // an index on an expression, which the parser doesn't follow

  // "column = 'text'", alone or as one side of an AND.
  private def equalityKey(where: Expr, column: String): Option[String] = where match
    case Expr.Binary("AND", left, right) => equalityKey(left, column).orElse(equalityKey(right, column))
    // Text keys only: the index stores numbers and text differently, and a
    // numeric literal against a text column would need type conversions.
    case Expr.Binary("=", Expr.Column(name), Expr.Literal(value: String)) if name.equalsIgnoreCase(column) =>
      Some(value)
    case Expr.Binary("=", Expr.Literal(value: String), Expr.Column(name)) if name.equalsIgnoreCase(column) =>
      Some(value)
    case _ => None

  private def expandStar(columns: List[Expr], definition: CreateTable): List[Expr] =
    columns.flatMap {
      case Expr.Star => definition.columns.map(Expr.Column(_))
      case column    => List(column)
    }

  private def checkColumns(expr: Expr, definition: CreateTable): Unit = expr match
    case Expr.Column(name) =>
      if Row.indexOf(definition, name) < 0 && !isRowidName(name) then
        throw QueryException(s"no such column: $name")
    case Expr.Binary(_, left, right) =>
      checkColumns(left, definition)
      checkColumns(right, definition)
    case _ => ()

  private def isRowidName(name: String): Boolean =
    Set("rowid", "oid", "_rowid_").contains(name.toLowerCase(Locale.ROOT))

  // The INTEGER PRIMARY KEY column is filled in from the rowid.
  private final case class Row(rowid: Long, values: Vector[Value], definition: CreateTable):
    def get(name: String): Value =
      val index = Row.indexOf(definition, name)
      // An unknown name is rowid, oid or _rowid_: checkColumns already made sure of that.
      if index < 0 || definition.rowidAlias.contains(index) then rowid
      else
        // Rows written before an ALTER TABLE ADD COLUMN are short the new columns.
        val value = if index < values.size then values(index) else null
        value match
          case whole: Long if definition.isReal(index) => whole.toDouble
          case _                                       => value

  private object Row:
    def indexOf(definition: CreateTable, name: String): Int =
      definition.columns.indexWhere(_.equalsIgnoreCase(name))

  // Booleans are 1, 0 or null (unknown), as in SQL.
  private def evaluate(expr: Expr, row: Row): Value = expr match
    case Expr.Column(name)  => row.get(name)
    case Expr.Literal(value) => value
    case Expr.Binary("AND", left, right) =>
      val a = evaluate(left, row)
      if a != null && !isTrue(a) then 0L
      else
        val b = evaluate(right, row)
        if b != null && !isTrue(b) then 0L
        else if a == null || b == null then null
        else 1L
    case Expr.Binary("OR", left, right) =>
      val a = evaluate(left, row)
      if isTrue(a) then 1L
      else
        val b = evaluate(right, row)
        if isTrue(b) then 1L
        else if a == null || b == null then null
        else 0L
    case Expr.Binary(operator, left, right) => compare(operator, evaluate(left, row), evaluate(right, row))
    case other                              => throw new IllegalStateException(s"can't evaluate $other per row")

  private def compare(operator: String, a: Value, b: Value): Value =
    if a == null || b == null then null // anything compared with NULL is unknown
    else
      val cmp = Values.compareLoosely(a, b)
      val holds = operator match
        case "="  => cmp == 0
        case "!=" => cmp != 0
        case "<"  => cmp < 0
        case "<=" => cmp <= 0
        case ">"  => cmp > 0
        case ">=" => cmp >= 0
        case _    => throw new IllegalStateException(s"unknown operator $operator")
      if holds then 1L else 0L

  private def isTrue(value: Value): Boolean = value match
    case n: Long   => n != 0
    case d: Double => d != 0
    case s: String =>
      try java.lang.Double.parseDouble(s.strip()) != 0
      catch case _: NumberFormatException => false
    case _ => false
