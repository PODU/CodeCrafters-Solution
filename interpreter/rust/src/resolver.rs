//! Runs once over the program before it executes. It works out, for every
//! variable use, how many scopes out its declaration lives, so a closure keeps
//! seeing the variable it closed over even if a same-named one appears later.
//! It also catches mistakes like returning from top-level code.

use std::collections::HashMap;

use crate::ast::{ClassDecl, Expr, ExprId, FunctionDecl, Stmt};
use crate::interpreter::Interpreter;
use crate::reporter::Reporter;
use crate::token::Token;

#[derive(Clone, Copy, PartialEq, Eq)]
enum FunctionKind {
    None,
    Function,
    Method,
    Initializer,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ClassKind {
    None,
    Class,
    Subclass,
}

pub struct Resolver<'a> {
    interpreter: &'a mut Interpreter,
    reporter: &'a mut Reporter,
    /// Innermost scope last. Each maps a name to whether its initializer has finished. Globals aren't tracked.
    scopes: Vec<HashMap<String, bool>>,
    current_function: FunctionKind,
    current_class: ClassKind,
}

impl<'a> Resolver<'a> {
    pub fn new(interpreter: &'a mut Interpreter, reporter: &'a mut Reporter) -> Self {
        Resolver {
            interpreter,
            reporter,
            scopes: Vec::new(),
            current_function: FunctionKind::None,
            current_class: ClassKind::None,
        }
    }

    pub fn resolve(&mut self, statements: &[Stmt]) {
        for statement in statements {
            self.resolve_stmt(statement);
        }
    }

    fn resolve_stmt(&mut self, stmt: &Stmt) {
        match stmt {
            Stmt::Block(statements) => {
                self.begin_scope();
                self.resolve(statements);
                self.end_scope();
            }
            Stmt::Var { name, initializer } => {
                self.declare(name);
                if let Some(initializer) = initializer {
                    self.resolve_expr(initializer);
                }
                self.define(name);
            }
            Stmt::Function(function) => {
                // Defined before the body is resolved, so a function can call itself.
                self.declare(&function.name);
                self.define(&function.name);
                self.resolve_function(function, FunctionKind::Function);
            }
            Stmt::Class(class) => self.resolve_class(class),
            Stmt::Expression(expr) => self.resolve_expr(expr),
            Stmt::If {
                condition,
                then_branch,
                else_branch,
            } => {
                self.resolve_expr(condition);
                self.resolve_stmt(then_branch);
                if let Some(else_branch) = else_branch {
                    self.resolve_stmt(else_branch);
                }
            }
            Stmt::Print(expr) => self.resolve_expr(expr),
            Stmt::Return { keyword, value } => {
                if self.current_function == FunctionKind::None {
                    self.reporter.error_token(keyword, "Can't return from top-level code.");
                }
                if let Some(value) = value {
                    if self.current_function == FunctionKind::Initializer {
                        self.reporter
                            .error_token(keyword, "Can't return a value from an initializer.");
                    }
                    self.resolve_expr(value);
                }
            }
            Stmt::While { condition, body } => {
                self.resolve_expr(condition);
                self.resolve_stmt(body);
            }
        }
    }

    fn resolve_class(&mut self, class: &ClassDecl) {
        let enclosing_class = self.current_class;
        self.current_class = ClassKind::Class;
        self.declare(&class.name);
        self.define(&class.name);

        if let Some(superclass) = &class.superclass {
            if class.name.lexeme == superclass.name.lexeme {
                self.reporter
                    .error_token(&superclass.name, "A class can't inherit from itself.");
            }
            self.current_class = ClassKind::Subclass;
            self.resolve_variable(superclass.id, &superclass.name);
            // Methods of a subclass sit inside an extra scope that holds "super".
            self.begin_scope();
            self.define_name("super");
        }

        self.begin_scope();
        self.define_name("this");
        for method in &class.methods {
            let kind = if &*method.name.lexeme == "init" {
                FunctionKind::Initializer
            } else {
                FunctionKind::Method
            };
            self.resolve_function(method, kind);
        }
        self.end_scope();

        if class.superclass.is_some() {
            self.end_scope();
        }
        self.current_class = enclosing_class;
    }

    fn resolve_function(&mut self, function: &FunctionDecl, kind: FunctionKind) {
        let enclosing_function = self.current_function;
        self.current_function = kind;
        self.begin_scope();
        for param in &function.params {
            self.declare(param);
            self.define(param);
        }
        self.resolve(&function.body);
        self.end_scope();
        self.current_function = enclosing_function;
    }

    fn resolve_expr(&mut self, expr: &Expr) {
        match expr {
            Expr::Variable { id, name } => self.resolve_variable(*id, name),
            Expr::Assign { id, name, value } => {
                self.resolve_expr(value);
                self.resolve_local(*id, name);
            }
            Expr::Binary { left, right, .. } | Expr::Logical { left, right, .. } => {
                self.resolve_expr(left);
                self.resolve_expr(right);
            }
            Expr::Call {
                callee, arguments, ..
            } => {
                self.resolve_expr(callee);
                for argument in arguments {
                    self.resolve_expr(argument);
                }
            }
            Expr::Get { object, .. } => self.resolve_expr(object),
            Expr::Set { object, value, .. } => {
                self.resolve_expr(value);
                self.resolve_expr(object);
            }
            Expr::Grouping(inner) => self.resolve_expr(inner),
            Expr::Unary { right, .. } => self.resolve_expr(right),
            Expr::Literal(_) => {}
            Expr::This { id, keyword } => {
                if self.current_class == ClassKind::None {
                    self.reporter
                        .error_token(keyword, "Can't use 'this' outside of a class.");
                } else {
                    self.resolve_local(*id, keyword);
                }
            }
            Expr::Super { id, keyword, .. } => {
                if self.current_class == ClassKind::None {
                    self.reporter
                        .error_token(keyword, "Can't use 'super' outside of a class.");
                } else if self.current_class != ClassKind::Subclass {
                    self.reporter
                        .error_token(keyword, "Can't use 'super' in a class with no superclass.");
                } else {
                    self.resolve_local(*id, keyword);
                }
            }
        }
    }

    fn resolve_variable(&mut self, id: ExprId, name: &Token) {
        let in_own_initializer = self
            .scopes
            .last()
            .is_some_and(|scope| scope.get(&*name.lexeme) == Some(&false));
        if in_own_initializer {
            self.reporter
                .error_token(name, "Can't read local variable in its own initializer.");
        }
        self.resolve_local(id, name);
    }

    /// Tells the interpreter how many scopes out the name lives. Nothing found means it's a global.
    fn resolve_local(&mut self, id: ExprId, name: &Token) {
        for (depth, scope) in self.scopes.iter().rev().enumerate() {
            if scope.contains_key(&*name.lexeme) {
                self.interpreter.resolve(id, depth);
                return;
            }
        }
    }

    fn begin_scope(&mut self) {
        self.scopes.push(HashMap::new());
    }

    fn end_scope(&mut self) {
        self.scopes.pop();
    }

    /// Declared but not ready yet, so its own initializer can't read it.
    fn declare(&mut self, name: &Token) {
        let Some(scope) = self.scopes.last_mut() else {
            return;
        };
        if scope.contains_key(&*name.lexeme) {
            self.reporter
                .error_token(name, "Already a variable with this name in this scope.");
        }
        scope.insert(name.lexeme.to_string(), false);
    }

    fn define(&mut self, name: &Token) {
        self.define_name(&name.lexeme);
    }

    fn define_name(&mut self, name: &str) {
        if let Some(scope) = self.scopes.last_mut() {
            scope.insert(name.to_string(), true);
        }
    }
}
