package codecrafters_interpreter

import scala.collection.mutable
import scala.util.control.NoStackTrace

final class RuntimeError(val token: Token, message: String) extends RuntimeException(message) with NoStackTrace

final class ReturnSignal(val value: Any) extends RuntimeException with NoStackTrace

trait LoxCallable:
  def arity: Int
  def call(interpreter: Interpreter, arguments: List[Any]): Any

final class NativeFunction(val arity: Int, body: List[Any] => Any) extends LoxCallable:
  def call(interpreter: Interpreter, arguments: List[Any]): Any = body(arguments)

  override def toString: String = "<native fn>"

final class LoxFunction(declaration: Stmt.Function, closure: Environment, isInitializer: Boolean) extends LoxCallable:
  def bind(instance: LoxInstance): LoxFunction =
    val env = new Environment(Some(closure))
    env.define("this", instance)
    new LoxFunction(declaration, env, isInitializer)

  def arity: Int = declaration.params.size

  def call(interpreter: Interpreter, arguments: List[Any]): Any =
    val env = new Environment(Some(closure))
    for (param, arg) <- declaration.params.zip(arguments) do
      env.define(param.lexeme, arg)

    val returned: Any =
      try
        interpreter.executeBlock(declaration.body, env)
        null
      catch
        case signal: ReturnSignal => signal.value
    // init always hands back the instance, even after a bare "return;".
    if isInitializer then closure.getAt(0, "this") else returned

  override def toString: String = s"<fn ${declaration.name.lexeme}>"

final class LoxClass(val name: String, superclass: Option[LoxClass], methods: Map[String, LoxFunction]) extends LoxCallable:
  def findMethod(methodName: String): Option[LoxFunction] =
    methods.get(methodName).orElse(superclass.flatMap(_.findMethod(methodName)))

  def call(interpreter: Interpreter, arguments: List[Any]): Any =
    val instance = new LoxInstance(this)
    findMethod("init").foreach(_.bind(instance).call(interpreter, arguments))
    instance

  def arity: Int = findMethod("init").fold(0)(_.arity)

  override def toString: String = name

final class LoxInstance(loxClass: LoxClass):
  private val fields = mutable.HashMap.empty[String, Any]

  // Fields shadow methods of the same name.
  def get(name: Token): Any =
    if fields.contains(name.lexeme) then fields(name.lexeme)
    else
      loxClass.findMethod(name.lexeme) match
        case Some(method) => method.bind(this)
        case None => throw new RuntimeError(name, s"Undefined property '${name.lexeme}'.")

  def set(name: Token, value: Any): Unit = fields(name.lexeme) = value

  override def toString: String = s"${loxClass.name} instance"
