# frozen_string_literal: true

module Lox
  # Walks the syntax tree and runs it. Lox values are Ruby ones: nil, true/false, Float and String,
  # plus the classes in runtime.rb.
  class Interpreter
    attr_reader :globals

    def initialize(out)
      @out = out # printed lines, written by main once the program ends
      @globals = Environment.new
      @environment = @globals
      # Keyed by node identity: two identical "a" expressions can live in different scopes.
      @local_depths = {}.compare_by_identity
      @globals.define("clock", NativeClock.new)
    end

    # Called by the resolver for every variable that isn't a global.
    def resolve(expr, depth)
      @local_depths[expr] = depth
    end

    def execute_all(statements)
      statements.each { |statement| execute(statement) }
    end

    # Only false and nil are falsey. Everything else, including 0 and "", is true.
    def self.truthy?(value)
      !(value.nil? || value == false)
    end

    # Values of different types are never equal (so true != 1). Numbers compare as IEEE doubles.
    def self.lox_equal?(a, b)
      return a == b if a.nil? || b.nil?
      return a == b if [a, b].all? { |v| v == true || v == false }
      return a == b if (a.is_a?(Float) && b.is_a?(Float)) || (a.is_a?(String) && b.is_a?(String))

      a.equal?(b)
    end

    def self.stringify(value)
      case value
      when nil then "nil"
      when Float then Numbers.plain(value)
      else value.to_s
      end
    end

    def execute(stmt)
      case stmt
      when Ast::Expression then evaluate(stmt.expression)
      when Ast::Print then @out << Interpreter.stringify(evaluate(stmt.expression))
      when Ast::Var
        @environment.define(stmt.name.lexeme, stmt.initializer && evaluate(stmt.initializer))
      when Ast::Block then execute_block(stmt.statements, Environment.new(@environment))
      when Ast::If
        if Interpreter.truthy?(evaluate(stmt.condition))
          execute(stmt.then_branch)
        elsif stmt.else_branch
          execute(stmt.else_branch)
        end
      when Ast::While
        execute(stmt.body) while Interpreter.truthy?(evaluate(stmt.condition))
      when Ast::Function
        @environment.define(stmt.name.lexeme, LoxFunction.new(stmt, @environment, false))
      when Ast::Return
        raise ReturnValue.new(stmt.value && evaluate(stmt.value))
      when Ast::Class then define_class(stmt)
      end
    end

    def execute_block(statements, scope)
      previous = @environment
      begin
        @environment = scope
        statements.each { |statement| execute(statement) }
      ensure
        @environment = previous # also on errors and returns, which unwind through here
      end
    end

    def define_class(stmt)
      superclass = nil
      if stmt.superclass
        superclass = evaluate(stmt.superclass)
        raise RuntimeError.new(stmt.superclass.name, "Superclass must be a class.") unless superclass.is_a?(LoxClass)
      end

      @environment.define(stmt.name.lexeme, nil)
      if superclass
        # Matches the extra scope the resolver made, so "super" sits where it expects.
        @environment = Environment.new(@environment)
        @environment.define("super", superclass)
      end

      methods = stmt.methods.to_h do |method|
        [method.name.lexeme, LoxFunction.new(method, @environment, method.name.lexeme == "init")]
      end
      klass = LoxClass.new(stmt.name.lexeme, superclass, methods)

      @environment = @environment.enclosing if superclass
      @environment.assign(stmt.name, klass)
    end

    def evaluate(expr)
      case expr
      when Ast::Literal then expr.value
      when Ast::Grouping then evaluate(expr.expression)
      when Ast::Unary
        right = evaluate(expr.right)
        return !Interpreter.truthy?(right) if expr.operator.type == :bang

        -number(expr.operator, right, "Operand must be a number.")
      when Ast::Binary then binary(expr)
      when Ast::Logical
        # Short-circuits, and hands back the operand itself rather than true or false.
        left = evaluate(expr.left)
        return left if (expr.operator.type == :or) == Interpreter.truthy?(left)

        evaluate(expr.right)
      when Ast::Variable then look_up(expr.name, expr)
      when Ast::Assign
        value = evaluate(expr.value)
        depth = @local_depths[expr]
        if depth
          @environment.assign_at(depth, expr.name, value)
        else
          @globals.assign(expr.name, value)
        end
        value
      when Ast::Call then call(expr)
      when Ast::Get
        object = evaluate(expr.object)
        raise RuntimeError.new(expr.name, "Only instances have properties.") unless object.is_a?(LoxInstance)

        object.get(expr.name)
      when Ast::Set
        object = evaluate(expr.object)
        raise RuntimeError.new(expr.name, "Only instances have fields.") unless object.is_a?(LoxInstance)

        value = evaluate(expr.value)
        object.set(expr.name, value)
        value
      when Ast::This then look_up(expr.keyword, expr)
      when Ast::Super then super_method(expr)
      else raise ArgumentError, "unexpected node #{expr.inspect}"
      end
    end

    private

    def binary(expr)
      left = evaluate(expr.left)
      right = evaluate(expr.right)
      operator = expr.operator

      case operator.type
      when :plus
        return left + right if left.is_a?(Float) && right.is_a?(Float)
        return left + right if left.is_a?(String) && right.is_a?(String)

        raise RuntimeError.new(operator, "Operands must be two numbers or two strings.")
      when :equal_equal then return Interpreter.lox_equal?(left, right)
      when :bang_equal then return !Interpreter.lox_equal?(left, right)
      end

      a = number(operator, left, "Operands must be numbers.")
      b = number(operator, right, "Operands must be numbers.")
      case operator.type
      when :minus then a - b
      when :star then a * b
      when :slash then a / b # Float division by zero gives Infinity or NaN, as Lox wants
      when :greater then a > b
      when :greater_equal then a >= b
      when :less then a < b
      when :less_equal then a <= b
      else raise ArgumentError, "unexpected binary operator #{operator.lexeme}"
      end
    end

    def call(expr)
      callee = evaluate(expr.callee)
      arguments = expr.arguments.map { |argument| evaluate(argument) }
      unless CALLABLE.any? { |kind| callee.is_a?(kind) }
        raise RuntimeError.new(expr.paren, "Can only call functions and classes.")
      end
      if arguments.length != callee.arity
        raise RuntimeError.new(expr.paren, "Expected #{callee.arity} arguments but got #{arguments.length}.")
      end

      callee.call(self, arguments)
    end

    def super_method(expr)
      depth = @local_depths[expr]
      superclass = @environment.get_at(depth, "super")
      # "this" always lives one scope inside the scope that holds "super".
      instance = @environment.get_at(depth - 1, "this")
      method = superclass.find_method(expr.method.lexeme)
      raise RuntimeError.new(expr.method, "Undefined property '#{expr.method.lexeme}'.") unless method

      method.bind(instance)
    end

    def look_up(name, expr)
      depth = @local_depths[expr]
      depth ? @environment.get_at(depth, name.lexeme) : @globals.get(name)
    end

    def number(operator, operand, message)
      return operand if operand.is_a?(Float)

      raise RuntimeError.new(operator, message)
    end
  end
end
