# frozen_string_literal: true

module Lox
  # Syntax tree nodes. Structs compare by value, so the resolver's depth map uses
  # compare_by_identity: two identical "a" expressions can live in different scopes.
  module Ast
    Assign = Struct.new(:name, :value)
    Binary = Struct.new(:left, :operator, :right)
    Call = Struct.new(:callee, :paren, :arguments)
    Get = Struct.new(:object, :name)
    Grouping = Struct.new(:expression)
    Literal = Struct.new(:value)
    Logical = Struct.new(:left, :operator, :right)
    Set = Struct.new(:object, :name, :value)
    Super = Struct.new(:keyword, :method)
    This = Struct.new(:keyword)
    Unary = Struct.new(:operator, :right)
    Variable = Struct.new(:name)

    Block = Struct.new(:statements)
    Class = Struct.new(:name, :superclass, :methods) # superclass is nil when there is none
    Expression = Struct.new(:expression)
    Function = Struct.new(:name, :params, :body)
    If = Struct.new(:condition, :then_branch, :else_branch) # else_branch may be nil
    Print = Struct.new(:expression)
    Return = Struct.new(:keyword, :value) # value is nil for a bare return
    Var = Struct.new(:name, :initializer) # initializer is nil for var x;
    While = Struct.new(:condition, :body)
  end
end
