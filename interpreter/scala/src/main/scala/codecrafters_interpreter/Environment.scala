package codecrafters_interpreter

import scala.collection.mutable

final class Environment(val enclosing: Option[Environment]):
  private val values = mutable.HashMap.empty[String, Any]

  // Redefining is fine: top-level `var a = 1; var a = 2;` is legal Lox.
  def define(name: String, value: Any): Unit = values(name) = value

  // Only used for globals; locals go through getAt.
  def get(name: Token): Any =
    if values.contains(name.lexeme) then values(name.lexeme)
    else
      enclosing match
        case Some(outer) => outer.get(name)
        case None => throw undefined(name)

  def assign(name: Token, value: Any): Unit =
    if values.contains(name.lexeme) then values(name.lexeme) = value
    else
      enclosing match
        case Some(outer) => outer.assign(name, value)
        case None => throw undefined(name)

  def getAt(distance: Int, name: String): Any = ancestor(distance).values.getOrElse(name, null)

  def assignAt(distance: Int, name: Token, value: Any): Unit = ancestor(distance).values(name.lexeme) = value

  private def ancestor(distance: Int): Environment =
    var env = this
    for _ <- 0 until distance do
      env = env.enclosing.getOrElse(throw new IllegalStateException("scope depth out of range"))
    env

  private def undefined(name: Token): RuntimeError =
    new RuntimeError(name, s"Undefined variable '${name.lexeme}'.")
