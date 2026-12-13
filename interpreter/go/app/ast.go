package main

// Expr is an expression node. Nodes are always used through pointers, so the
// resolver's depth map is keyed by node identity.
type Expr interface{ exprNode() }

type AssignExpr struct {
	Name  *Token
	Value Expr
}

type BinaryExpr struct {
	Left     Expr
	Operator *Token
	Right    Expr
}

type CallExpr struct {
	Callee    Expr
	Paren     *Token
	Arguments []Expr
}

type GetExpr struct {
	Object Expr
	Name   *Token
}

type GroupingExpr struct{ Expression Expr }

type LiteralExpr struct{ Value any }

type LogicalExpr struct {
	Left     Expr
	Operator *Token
	Right    Expr
}

type SetExpr struct {
	Object Expr
	Name   *Token
	Value  Expr
}

type SuperExpr struct {
	Keyword *Token
	Method  *Token
}

type ThisExpr struct{ Keyword *Token }

type UnaryExpr struct {
	Operator *Token
	Right    Expr
}

type VariableExpr struct{ Name *Token }

func (*AssignExpr) exprNode()   {}
func (*BinaryExpr) exprNode()   {}
func (*CallExpr) exprNode()     {}
func (*GetExpr) exprNode()      {}
func (*GroupingExpr) exprNode() {}
func (*LiteralExpr) exprNode()  {}
func (*LogicalExpr) exprNode()  {}
func (*SetExpr) exprNode()      {}
func (*SuperExpr) exprNode()    {}
func (*ThisExpr) exprNode()     {}
func (*UnaryExpr) exprNode()    {}
func (*VariableExpr) exprNode() {}

type Stmt interface{ stmtNode() }

type BlockStmt struct{ Statements []Stmt }

// ClassStmt.Superclass is nil when the class doesn't extend anything.
type ClassStmt struct {
	Name       *Token
	Superclass *VariableExpr
	Methods    []*FunctionStmt
}

type ExpressionStmt struct{ Expression Expr }

type FunctionStmt struct {
	Name   *Token
	Params []*Token
	Body   []Stmt
}

// IfStmt.ElseBranch is nil when there's no else.
type IfStmt struct {
	Condition  Expr
	ThenBranch Stmt
	ElseBranch Stmt
}

type PrintStmt struct{ Expression Expr }

// ReturnStmt.Value is nil for a bare return.
type ReturnStmt struct {
	Keyword *Token
	Value   Expr
}

// VarStmt.Initializer is nil for var x;
type VarStmt struct {
	Name        *Token
	Initializer Expr
}

type WhileStmt struct {
	Condition Expr
	Body      Stmt
}

func (*BlockStmt) stmtNode()      {}
func (*ClassStmt) stmtNode()      {}
func (*ExpressionStmt) stmtNode() {}
func (*FunctionStmt) stmtNode()   {}
func (*IfStmt) stmtNode()         {}
func (*PrintStmt) stmtNode()      {}
func (*ReturnStmt) stmtNode()     {}
func (*VarStmt) stmtNode()        {}
func (*WhileStmt) stmtNode()      {}
