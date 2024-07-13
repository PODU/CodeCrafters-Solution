#include "ast_printer.hpp"
#include "numbers.hpp"

namespace {

std::string wrap(const std::string& name, const Expr* a, const Expr* b = nullptr) {
    std::string text = "(" + name + " " + printAst(*a);
    if (b) text += " " + printAst(*b);
    return text + ")";
}

} // namespace

std::string printAst(const Expr& expr) {
    switch (expr.kind) {
        case Expr::BINARY: {
            const BinaryExpr& e = static_cast<const BinaryExpr&>(expr);
            return wrap(e.op.lexeme, e.left.get(), e.right.get());
        }
        case Expr::LOGICAL: {
            const LogicalExpr& e = static_cast<const LogicalExpr&>(expr);
            return wrap(e.op.lexeme, e.left.get(), e.right.get());
        }
        case Expr::GROUPING:
            return wrap("group", static_cast<const GroupingExpr&>(expr).expression.get());
        case Expr::UNARY: {
            const UnaryExpr& e = static_cast<const UnaryExpr&>(expr);
            return wrap(e.op.lexeme, e.right.get());
        }
        case Expr::LITERAL: {
            const Value& value = static_cast<const LiteralExpr&>(expr).value;
            return value.isNumber() ? numbers::literal(value.asNumber()) : value.toString();
        }
        case Expr::VARIABLE:
            return static_cast<const VariableExpr&>(expr).name.lexeme;
        case Expr::ASSIGN: {
            const AssignExpr& e = static_cast<const AssignExpr&>(expr);
            return wrap("= " + e.name.lexeme, e.value.get());
        }
        case Expr::CALL: {
            const CallExpr& e = static_cast<const CallExpr&>(expr);
            std::string text = "(call " + printAst(*e.callee);
            for (std::size_t i = 0; i < e.arguments.size(); i++) text += " " + printAst(*e.arguments[i]);
            return text + ")";
        }
        case Expr::GET: {
            const GetExpr& e = static_cast<const GetExpr&>(expr);
            return "(. " + printAst(*e.object) + " " + e.name.lexeme + ")";
        }
        case Expr::SET: {
            const SetExpr& e = static_cast<const SetExpr&>(expr);
            return "(= " + printAst(*e.object) + " " + e.name.lexeme + " " + printAst(*e.value) + ")";
        }
        case Expr::THIS:
            return "this";
        case Expr::SUPER:
            return "(super " + static_cast<const SuperExpr&>(expr).method.lexeme + ")";
    }
    return "";
}
