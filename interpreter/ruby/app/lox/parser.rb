# frozen_string_literal: true

module Lox
  # A recursive descent parser: one method per grammar rule, from lowest precedence (assignment)
  # down to primary. After an error it skips ahead to the next statement, so one mistake doesn't
  # hide the others.
  class Parser
    class ParseError < StandardError; end

    MAX_ARGUMENTS = 255
    STATEMENT_STARTS = %i[class fun var for if while print return].freeze

    def initialize(tokens, reporter)
      @tokens = tokens
      @reporter = reporter
      @current = 0
    end

    # For the parse and evaluate commands, where the input is one expression. nil after an error.
    def parse_expression
      expression
    rescue ParseError
      nil
    end

    def parse_program
      statements = []
      until at_end?
        statement = declaration
        statements << statement if statement
      end
      statements
    end

    private

    def declaration
      return class_declaration if match(:class)
      return function("function") if match(:fun)
      return var_declaration if match(:var)

      statement
    rescue ParseError
      synchronize
      nil
    end

    def class_declaration
      name = consume(:identifier, "Expect class name.")
      superclass = nil
      if match(:less)
        consume(:identifier, "Expect superclass name.")
        superclass = Ast::Variable.new(previous)
      end
      consume(:left_brace, "Expect '{' before class body.")
      methods = []
      methods << function("method") while !check(:right_brace) && !at_end?
      consume(:right_brace, "Expect '}' after class body.")
      Ast::Class.new(name, superclass, methods)
    end

    def function(kind)
      name = consume(:identifier, "Expect #{kind} name.")
      consume(:left_paren, "Expect '(' after #{kind} name.")
      parameters = []
      unless check(:right_paren)
        loop do
          error(peek, "Can't have more than 255 parameters.") if parameters.length >= MAX_ARGUMENTS
          parameters << consume(:identifier, "Expect parameter name.")
          break unless match(:comma)
        end
      end
      consume(:right_paren, "Expect ')' after parameters.")
      consume(:left_brace, "Expect '{' before #{kind} body.")
      Ast::Function.new(name, parameters, block)
    end

    def var_declaration
      name = consume(:identifier, "Expect variable name.")
      initializer = match(:equal) ? expression : nil
      consume(:semicolon, "Expect ';' after variable declaration.")
      Ast::Var.new(name, initializer)
    end

    def statement
      return for_statement if match(:for)
      return if_statement if match(:if)

      if match(:print)
        value = expression
        consume(:semicolon, "Expect ';' after value.")
        return Ast::Print.new(value)
      end
      return return_statement if match(:return)

      if match(:while)
        consume(:left_paren, "Expect '(' after 'while'.")
        condition = expression
        consume(:right_paren, "Expect ')' after condition.")
        return Ast::While.new(condition, statement)
      end
      return Ast::Block.new(block) if match(:left_brace)

      expr = expression
      consume(:semicolon, "Expect ';' after expression.")
      Ast::Expression.new(expr)
    end

    # There's no for loop at runtime. It becomes a while loop wrapped in a block.
    def for_statement
      consume(:left_paren, "Expect '(' after 'for'.")
      initializer =
        if match(:semicolon)
          nil
        elsif match(:var)
          var_declaration
        else
          expr = expression
          consume(:semicolon, "Expect ';' after expression.")
          Ast::Expression.new(expr)
        end

      condition = check(:semicolon) ? Ast::Literal.new(true) : expression
      consume(:semicolon, "Expect ';' after loop condition.")
      increment = check(:right_paren) ? nil : expression
      consume(:right_paren, "Expect ')' after for clauses.")

      body = statement
      body = Ast::Block.new([body, Ast::Expression.new(increment)]) if increment
      loop_stmt = Ast::While.new(condition, body)
      initializer ? Ast::Block.new([initializer, loop_stmt]) : loop_stmt
    end

    def if_statement
      consume(:left_paren, "Expect '(' after 'if'.")
      condition = expression
      consume(:right_paren, "Expect ')' after if condition.")
      then_branch = statement
      # An else belongs to the nearest if, which is what grabbing it right here does.
      else_branch = match(:else) ? statement : nil
      Ast::If.new(condition, then_branch, else_branch)
    end

    def return_statement
      keyword = previous
      value = check(:semicolon) ? nil : expression
      consume(:semicolon, "Expect ';' after return value.")
      Ast::Return.new(keyword, value)
    end

    def block
      statements = []
      while !check(:right_brace) && !at_end?
        statement = declaration
        statements << statement if statement
      end
      consume(:right_brace, "Expect '}' after block.")
      statements
    end

    def expression
      assignment
    end

    def assignment
      target = logic_or
      if match(:equal)
        equals = previous
        value = assignment # right associative: a = b = c
        # Only after parsing the left side do we learn it was an assignment, so check it's assignable.
        return Ast::Assign.new(target.name, value) if target.is_a?(Ast::Variable)
        return Ast::Set.new(target.object, target.name, value) if target.is_a?(Ast::Get)

        error(equals, "Invalid assignment target.")
      end
      target
    end

    def logic_or
      expr = logic_and
      expr = Ast::Logical.new(expr, previous, logic_and) while match(:or)
      expr
    end

    def logic_and
      expr = equality
      expr = Ast::Logical.new(expr, previous, equality) while match(:and)
      expr
    end

    def binary(operand, *types)
      expr = send(operand)
      expr = Ast::Binary.new(expr, previous, send(operand)) while match(*types)
      expr
    end

    def equality
      binary(:comparison, :bang_equal, :equal_equal)
    end

    def comparison
      binary(:term, :greater, :greater_equal, :less, :less_equal)
    end

    def term
      binary(:factor, :minus, :plus)
    end

    def factor
      binary(:unary, :slash, :star)
    end

    def unary
      return Ast::Unary.new(previous, unary) if match(:bang, :minus)

      call
    end

    def call
      expr = primary
      loop do
        if match(:left_paren)
          expr = finish_call(expr)
        elsif match(:dot)
          expr = Ast::Get.new(expr, consume(:identifier, "Expect property name after '.'."))
        else
          return expr
        end
      end
    end

    def finish_call(callee)
      arguments = []
      unless check(:right_paren)
        loop do
          error(peek, "Can't have more than 255 arguments.") if arguments.length >= MAX_ARGUMENTS
          arguments << expression
          break unless match(:comma)
        end
      end
      paren = consume(:right_paren, "Expect ')' after arguments.")
      Ast::Call.new(callee, paren, arguments)
    end

    def primary
      return Ast::Literal.new(false) if match(:false)
      return Ast::Literal.new(true) if match(:true)
      return Ast::Literal.new(nil) if match(:nil)
      return Ast::Literal.new(previous.literal) if match(:number, :string)

      if match(:super)
        keyword = previous
        consume(:dot, "Expect '.' after 'super'.")
        return Ast::Super.new(keyword, consume(:identifier, "Expect superclass method name."))
      end
      return Ast::This.new(previous) if match(:this)
      return Ast::Variable.new(previous) if match(:identifier)

      if match(:left_paren)
        expr = expression
        consume(:right_paren, "Expect ')' after expression.")
        return Ast::Grouping.new(expr)
      end
      raise error(peek, "Expect expression.")
    end

    def match(*types)
      return false unless types.any? { |type| check(type) }

      advance
      true
    end

    def consume(type, message)
      return advance if check(type)

      raise error(peek, message)
    end

    def check(type)
      !at_end? && peek.type == type
    end

    def advance
      @current += 1 unless at_end?
      previous
    end

    def at_end?
      peek.type == :eof
    end

    def peek
      @tokens[@current]
    end

    def previous
      @tokens[@current - 1]
    end

    # Reports the error and hands back an exception, for the caller to raise if it needs to unwind.
    def error(token, message)
      @reporter.error(token, message)
      ParseError.new(message)
    end

    # Skips tokens until we're probably at the start of a fresh statement.
    def synchronize
      advance
      until at_end?
        return if previous.type == :semicolon
        return if STATEMENT_STARTS.include?(peek.type)

        advance
      end
    end
  end
end
