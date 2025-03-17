use crate::ast::{Expr, LiteralValue};
use crate::numbers;

/// Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command.
pub fn print(expr: &Expr) -> String {
    match expr {
        Expr::Binary { left, operator, right } | Expr::Logical { left, operator, right } => {
            wrap(&operator.lexeme, &[&**left, &**right])
        }
        Expr::Grouping(inner) => wrap("group", &[&**inner]),
        Expr::Unary { operator, right } => wrap(&operator.lexeme, &[&**right]),
        Expr::Literal(value) => match value {
            LiteralValue::Nil => "nil".to_string(),
            LiteralValue::Bool(b) => b.to_string(),
            LiteralValue::Number(n) => numbers::literal(*n),
            LiteralValue::Str(s) => s.to_string(),
        },
        Expr::Variable { name, .. } => name.lexeme.to_string(),
        Expr::Assign { name, value, .. } => wrap(&format!("= {}", name.lexeme), &[&**value]),
        Expr::Call { callee, arguments, .. } => {
            let mut text = format!("(call {}", print(callee));
            for argument in arguments {
                text.push(' ');
                text.push_str(&print(argument));
            }
            text.push(')');
            text
        }
        Expr::Get { object, name } => format!("(. {} {})", print(object), name.lexeme),
        Expr::Set { object, name, value } => {
            format!("(= {} {} {})", print(object), name.lexeme, print(value))
        }
        Expr::This { .. } => "this".to_string(),
        Expr::Super { method, .. } => format!("(super {})", method.lexeme),
    }
}

fn wrap(name: &str, parts: &[&Expr]) -> String {
    let mut text = format!("({name}");
    for part in parts {
        text.push(' ');
        text.push_str(&print(part));
    }
    text.push(')');
    text
}
