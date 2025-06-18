# frozen_string_literal: true

module Lox
  # Runs once over the program before it executes. For every variable use it works out how many
  # scopes out its declaration lives, so a closure keeps seeing the variable it closed over even if
  # a same-named one appears later. It also catches mistakes like returning from top-level code.
  class Resolver
    def initialize(interpreter, reporter)
      @interpreter = interpreter
      @reporter = reporter
      # Each scope maps a name to whether its initializer has finished. Globals aren't tracked.
      @scopes = []
      @current_function = :none
      @current_class = :none
    end

    def resolve(statements)
      statements.each { |statement| resolve_stmt(statement) }
    end

    private

    def resolve_stmt(stmt)
      case stmt
      when Ast::Block
        begin_scope
        resolve(stmt.statements)
        end_scope
      when Ast::Var
        declare(stmt.name)
        resolve_expr(stmt.initializer) if stmt.initializer
        define(stmt.name)
      when Ast::Function
        # Defined before the body is resolved, so a function can call itself.
        declare(stmt.name)
        define(stmt.name)
        resolve_function(stmt, :function)
      when Ast::Class then resolve_class(stmt)
      when Ast::Expression, Ast::Print then resolve_expr(stmt.expression)
      when Ast::If
        resolve_expr(stmt.condition)
        resolve_stmt(stmt.then_branch)
        resolve_stmt(stmt.else_branch) if stmt.else_branch
      when Ast::Return
        @reporter.error(stmt.keyword, "Can't return from top-level code.") if @current_function == :none
        if stmt.value
          if @current_function == :initializer
            @reporter.error(stmt.keyword, "Can't return a value from an initializer.")
          end
          resolve_expr(stmt.value)
        end
      when Ast::While
        resolve_expr(stmt.condition)
        resolve_stmt(stmt.body)
      end
    end

    def resolve_class(stmt)
      enclosing_class = @current_class
      @current_class = :class
      declare(stmt.name)
      define(stmt.name)

      if stmt.superclass
        if stmt.name.lexeme == stmt.superclass.name.lexeme
          @reporter.error(stmt.superclass.name, "A class can't inherit from itself.")
        end
        @current_class = :subclass
        resolve_expr(stmt.superclass)
        # Methods of a subclass sit inside an extra scope that holds "super".
        begin_scope
        @scopes.last["super"] = true
      end

      begin_scope
      @scopes.last["this"] = true
      stmt.methods.each do |method|
        resolve_function(method, method.name.lexeme == "init" ? :initializer : :method)
      end
      end_scope

      end_scope if stmt.superclass
      @current_class = enclosing_class
    end

    def resolve_function(function, kind)
      enclosing_function = @current_function
      @current_function = kind
      begin_scope
      function.params.each do |param|
        declare(param)
        define(param)
      end
      resolve(function.body)
      end_scope
      @current_function = enclosing_function
    end

    def resolve_expr(expr)
      case expr
      when Ast::Variable
        if !@scopes.empty? && @scopes.last[expr.name.lexeme] == false
          @reporter.error(expr.name, "Can't read local variable in its own initializer.")
        end
        resolve_local(expr, expr.name)
      when Ast::Assign
        resolve_expr(expr.value)
        resolve_local(expr, expr.name)
      when Ast::Binary, Ast::Logical
        resolve_expr(expr.left)
        resolve_expr(expr.right)
      when Ast::Call
        resolve_expr(expr.callee)
        expr.arguments.each { |argument| resolve_expr(argument) }
      when Ast::Get then resolve_expr(expr.object)
      when Ast::Set
        resolve_expr(expr.value)
        resolve_expr(expr.object)
      when Ast::Grouping then resolve_expr(expr.expression)
      when Ast::Unary then resolve_expr(expr.right)
      when Ast::Literal then nil
      when Ast::This
        if @current_class == :none
          @reporter.error(expr.keyword, "Can't use 'this' outside of a class.")
        else
          resolve_local(expr, expr.keyword)
        end
      when Ast::Super
        if @current_class == :none
          @reporter.error(expr.keyword, "Can't use 'super' outside of a class.")
        elsif @current_class != :subclass
          @reporter.error(expr.keyword, "Can't use 'super' in a class with no superclass.")
        else
          resolve_local(expr, expr.keyword)
        end
      end
    end

    # Tells the interpreter how many scopes out the name lives. Nothing found means it's a global.
    def resolve_local(expr, name)
      @scopes.reverse_each.with_index do |scope, depth|
        if scope.key?(name.lexeme)
          @interpreter.resolve(expr, depth)
          return
        end
      end
    end

    def begin_scope
      @scopes.push({})
    end

    def end_scope
      @scopes.pop
    end

    # Declared but not ready yet, so its own initializer can't read it.
    def declare(name)
      return if @scopes.empty?

      scope = @scopes.last
      @reporter.error(name, "Already a variable with this name in this scope.") if scope.key?(name.lexeme)
      scope[name.lexeme] = false
    end

    def define(name)
      @scopes.last[name.lexeme] = true unless @scopes.empty?
    end
  end
end
