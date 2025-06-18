# frozen_string_literal: true

module Lox
  # One scope's variables, plus a link to the scope around it.
  class Environment
    attr_reader :enclosing, :values

    def initialize(enclosing = nil)
      @enclosing = enclosing
      @values = {}
    end

    # Redefining is fine: at the top level, var a = 1; var a = 2; is allowed.
    def define(name, value)
      @values[name] = value
    end

    # Only used for globals. Locals are found by distance, through get_at.
    def get(name)
      env = self
      while env
        return env.values[name.lexeme] if env.values.key?(name.lexeme)

        env = env.enclosing
      end
      raise RuntimeError.new(name, "Undefined variable '#{name.lexeme}'.")
    end

    def assign(name, value)
      env = self
      while env
        return env.values[name.lexeme] = value if env.values.key?(name.lexeme)

        env = env.enclosing
      end
      raise RuntimeError.new(name, "Undefined variable '#{name.lexeme}'.")
    end

    def get_at(distance, name)
      ancestor(distance).values[name]
    end

    def assign_at(distance, name, value)
      ancestor(distance).values[name.lexeme] = value
    end

    def ancestor(distance)
      env = self
      distance.times { env = env.enclosing }
      env
    end
  end

  # Unwinds out of a function body when a return statement runs.
  class ReturnValue < StandardError
    attr_reader :value

    def initialize(value)
      super("return")
      @value = value
    end
  end

  # Anything that can go before (...) responds to arity and call: functions, classes and natives.
  class NativeClock
    def arity = 0

    def call(_interpreter, _arguments)
      Process.clock_gettime(Process::CLOCK_REALTIME)
    end

    def to_s = "<native fn>"
  end

  class LoxFunction
    def initialize(declaration, closure, initializer)
      @declaration = declaration
      @closure = closure
      @initializer = initializer
    end

    # A copy of this method with "this" pointing at the given instance.
    def bind(instance)
      env = Environment.new(@closure)
      env.define("this", instance)
      LoxFunction.new(@declaration, env, @initializer)
    end

    def arity = @declaration.params.length

    def call(interpreter, arguments)
      env = Environment.new(@closure)
      @declaration.params.each_with_index { |param, i| env.define(param.lexeme, arguments[i]) }
      begin
        interpreter.execute_block(@declaration.body, env)
      rescue ReturnValue => e
        # A bare "return;" inside init still hands back the instance.
        return @initializer ? @closure.get_at(0, "this") : e.value
      end
      @initializer ? @closure.get_at(0, "this") : nil
    end

    def to_s = "<fn #{@declaration.name.lexeme}>"
  end

  class LoxClass
    attr_reader :name

    def initialize(name, superclass, methods)
      @name = name
      @superclass = superclass
      @methods = methods
    end

    # Looks in this class first, then up the chain of superclasses.
    def find_method(name)
      return @methods[name] if @methods.key?(name)

      @superclass&.find_method(name)
    end

    # Calling a class makes an instance and runs init, if there is one, with the arguments.
    def call(interpreter, arguments)
      instance = LoxInstance.new(self)
      find_method("init")&.bind(instance)&.call(interpreter, arguments)
      instance
    end

    def arity
      initializer = find_method("init")
      initializer ? initializer.arity : 0
    end

    def to_s = @name
  end

  class LoxInstance
    def initialize(klass)
      @klass = klass
      @fields = {}
    end

    # Fields win over methods, so a field can shadow a method of the same name.
    def get(name)
      return @fields[name.lexeme] if @fields.key?(name.lexeme)

      method = @klass.find_method(name.lexeme)
      return method.bind(self) if method

      raise RuntimeError.new(name, "Undefined property '#{name.lexeme}'.")
    end

    def set(name, value)
      @fields[name.lexeme] = value
    end

    def to_s = "#{@klass.name} instance"
  end

  CALLABLE = [NativeClock, LoxFunction, LoxClass].freeze
end
