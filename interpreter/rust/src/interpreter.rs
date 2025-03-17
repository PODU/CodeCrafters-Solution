use std::collections::HashMap;
use std::io::Write;
use std::rc::Rc;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::ast::{ClassDecl, Expr, ExprId, LiteralValue, Stmt};
use crate::environment::{self, Env, Environment};
use crate::token::{Token, TokenType};
use crate::value::{LoxClass, LoxFunction, LoxInstance, NativeFunction, Value};

/// An error while the program runs. The line comes from the token where it happened.
pub struct RuntimeError {
    pub line: usize,
    pub message: String,
}

impl RuntimeError {
    pub fn new(token: &Token, message: impl Into<String>) -> Self {
        RuntimeError {
            line: token.line,
            message: message.into(),
        }
    }
}

/// Why a statement stopped early: a return statement unwinding to its call, or a runtime error.
pub enum Unwind {
    Return(Value),
    Error(RuntimeError),
}

impl From<RuntimeError> for Unwind {
    fn from(error: RuntimeError) -> Self {
        Unwind::Error(error)
    }
}

pub struct Interpreter {
    globals: Env,
    environment: Env,
    /// Scope distances from the resolver, keyed by node id. Missing means global.
    locals: HashMap<ExprId, usize>,
    out: Box<dyn Write>,
}

impl Interpreter {
    pub fn new(out: Box<dyn Write>) -> Self {
        let globals = Environment::new(None);
        globals.borrow_mut().define(
            "clock",
            Value::Native(Rc::new(NativeFunction {
                arity: 0,
                function: clock,
            })),
        );
        Interpreter {
            environment: Rc::clone(&globals),
            globals,
            locals: HashMap::new(),
            out,
        }
    }

    /// Called by the resolver for every variable that isn't a global.
    pub fn resolve(&mut self, id: ExprId, depth: usize) {
        self.locals.insert(id, depth);
    }

    pub fn write_line(&mut self, text: &str) {
        // A closed stdout can't be reported anywhere useful, so write errors are ignored.
        let _ = writeln!(self.out, "{text}");
    }

    pub fn flush(&mut self) {
        let _ = self.out.flush();
    }

    pub fn interpret(&mut self, program: &[Stmt]) -> Result<(), RuntimeError> {
        for statement in program {
            match self.execute(statement) {
                // The resolver rejects top-level returns, so Return can't really get here.
                Ok(()) | Err(Unwind::Return(_)) => {}
                Err(Unwind::Error(error)) => return Err(error),
            }
        }
        Ok(())
    }

    fn execute(&mut self, stmt: &Stmt) -> Result<(), Unwind> {
        match stmt {
            Stmt::Expression(expr) => {
                self.evaluate(expr)?;
            }
            Stmt::Print(expr) => {
                let text = self.evaluate(expr)?.to_string();
                self.write_line(&text);
            }
            Stmt::Var { name, initializer } => {
                let value = match initializer {
                    Some(initializer) => self.evaluate(initializer)?,
                    None => Value::Nil,
                };
                self.environment.borrow_mut().define(&name.lexeme, value);
            }
            Stmt::Block(statements) => {
                let scope = Environment::new(Some(Rc::clone(&self.environment)));
                self.execute_block(statements, scope)?;
            }
            Stmt::If {
                condition,
                then_branch,
                else_branch,
            } => {
                if self.evaluate(condition)?.is_truthy() {
                    self.execute(then_branch)?;
                } else if let Some(else_branch) = else_branch {
                    self.execute(else_branch)?;
                }
            }
            Stmt::While { condition, body } => {
                while self.evaluate(condition)?.is_truthy() {
                    self.execute(body)?;
                }
            }
            Stmt::Function(declaration) => {
                let function = LoxFunction::new(Rc::clone(declaration), Rc::clone(&self.environment), false);
                self.environment
                    .borrow_mut()
                    .define(&declaration.name.lexeme, Value::Function(Rc::new(function)));
            }
            Stmt::Return { value, .. } => {
                let value = match value {
                    Some(value) => self.evaluate(value)?,
                    None => Value::Nil,
                };
                return Err(Unwind::Return(value));
            }
            Stmt::Class(class) => self.define_class(class)?,
        }
        Ok(())
    }

    /// Runs statements in the given scope, and always restores the current one afterwards,
    /// also when an error or a return unwinds through here.
    pub fn execute_block(&mut self, statements: &[Stmt], scope: Env) -> Result<(), Unwind> {
        let previous = std::mem::replace(&mut self.environment, scope);
        let mut result = Ok(());
        for statement in statements {
            if let Err(unwind) = self.execute(statement) {
                result = Err(unwind);
                break;
            }
        }
        self.environment = previous;
        result
    }

    fn define_class(&mut self, class: &ClassDecl) -> Result<(), RuntimeError> {
        let superclass = match &class.superclass {
            Some(superclass) => match self.look_up(superclass.id, &superclass.name)? {
                Value::Class(superclass) => Some(superclass),
                _ => return Err(RuntimeError::new(&superclass.name, "Superclass must be a class.")),
            },
            None => None,
        };

        self.environment.borrow_mut().define(&class.name.lexeme, Value::Nil);
        if let Some(superclass) = &superclass {
            // Matches the extra scope the resolver made, so "super" sits where it expects.
            let scope = Environment::new(Some(Rc::clone(&self.environment)));
            scope.borrow_mut().define("super", Value::Class(Rc::clone(superclass)));
            self.environment = scope;
        }

        let mut methods = HashMap::new();
        for method in &class.methods {
            let is_initializer = &*method.name.lexeme == "init";
            let function = LoxFunction::new(Rc::clone(method), Rc::clone(&self.environment), is_initializer);
            methods.insert(method.name.lexeme.to_string(), Rc::new(function));
        }
        let has_superclass = superclass.is_some();
        let class_value = LoxClass::new(class.name.lexeme.to_string(), superclass, methods);

        if has_superclass {
            let enclosing = self
                .environment
                .borrow()
                .enclosing
                .clone()
                .expect("the super scope has an enclosing scope");
            self.environment = enclosing;
        }
        self.environment
            .borrow_mut()
            .assign(&class.name, Value::Class(Rc::new(class_value)))
    }

    pub fn evaluate(&mut self, expr: &Expr) -> Result<Value, RuntimeError> {
        match expr {
            Expr::Literal(literal) => Ok(match literal {
                LiteralValue::Nil => Value::Nil,
                LiteralValue::Bool(b) => Value::Bool(*b),
                LiteralValue::Number(n) => Value::Number(*n),
                LiteralValue::Str(s) => Value::Str(Rc::clone(s)),
            }),
            Expr::Grouping(inner) => self.evaluate(inner),
            Expr::Unary { operator, right } => {
                let right = self.evaluate(right)?;
                if operator.kind == TokenType::Bang {
                    Ok(Value::Bool(!right.is_truthy()))
                } else {
                    let number = number_operand(operator, &right, "Operand must be a number.")?;
                    Ok(Value::Number(-number))
                }
            }
            Expr::Binary { left, operator, right } => self.binary(left, operator, right),
            Expr::Logical { left, operator, right } => {
                // Short-circuits, and hands back the operand itself rather than true or false.
                let left = self.evaluate(left)?;
                let is_or = operator.kind == TokenType::Or;
                if is_or == left.is_truthy() {
                    Ok(left)
                } else {
                    self.evaluate(right)
                }
            }
            Expr::Variable { id, name } => self.look_up(*id, name),
            Expr::Assign { id, name, value } => {
                let value = self.evaluate(value)?;
                match self.locals.get(id).copied() {
                    Some(depth) => environment::assign_at(&self.environment, depth, &name.lexeme, value.clone()),
                    None => self.globals.borrow_mut().assign(name, value.clone())?,
                }
                Ok(value)
            }
            Expr::Call {
                callee,
                paren,
                arguments,
            } => {
                let callee = self.evaluate(callee)?;
                let mut values = Vec::with_capacity(arguments.len());
                for argument in arguments {
                    values.push(self.evaluate(argument)?);
                }
                self.call(&callee, values, paren)
            }
            Expr::Get { object, name } => match self.evaluate(object)? {
                Value::Instance(instance) => LoxInstance::get(&instance, name),
                _ => Err(RuntimeError::new(name, "Only instances have properties.")),
            },
            Expr::Set { object, name, value } => {
                let Value::Instance(instance) = self.evaluate(object)? else {
                    return Err(RuntimeError::new(name, "Only instances have fields."));
                };
                let value = self.evaluate(value)?;
                instance.set(name, value.clone());
                Ok(value)
            }
            Expr::This { id, keyword } => self.look_up(*id, keyword),
            Expr::Super { id, method, .. } => self.super_method(*id, method),
        }
    }

    fn binary(&mut self, left: &Expr, operator: &Token, right: &Expr) -> Result<Value, RuntimeError> {
        let left = self.evaluate(left)?;
        let right = self.evaluate(right)?;

        match operator.kind {
            TokenType::Plus => {
                return match (&left, &right) {
                    (Value::Number(a), Value::Number(b)) => Ok(Value::Number(a + b)),
                    (Value::Str(a), Value::Str(b)) => {
                        let mut joined = String::with_capacity(a.len() + b.len());
                        joined.push_str(a);
                        joined.push_str(b);
                        Ok(Value::Str(Rc::from(joined)))
                    }
                    _ => Err(RuntimeError::new(operator, "Operands must be two numbers or two strings.")),
                };
            }
            TokenType::EqualEqual => return Ok(Value::Bool(left.equals(&right))),
            TokenType::BangEqual => return Ok(Value::Bool(!left.equals(&right))),
            _ => {} // everything else needs two numbers, checked below
        }

        let a = number_operand(operator, &left, "Operands must be numbers.")?;
        let b = number_operand(operator, &right, "Operands must be numbers.")?;
        let result = match operator.kind {
            TokenType::Minus => Value::Number(a - b),
            TokenType::Star => Value::Number(a * b),
            TokenType::Slash => Value::Number(a / b), // dividing by zero gives infinity, as with any double
            TokenType::Greater => Value::Bool(a > b),
            TokenType::GreaterEqual => Value::Bool(a >= b),
            TokenType::Less => Value::Bool(a < b),
            TokenType::LessEqual => Value::Bool(a <= b),
            _ => unreachable!("unexpected binary operator {}", operator.lexeme),
        };
        Ok(result)
    }

    /// Callee and arguments are already evaluated; only now is the callee checked.
    fn call(&mut self, callee: &Value, arguments: Vec<Value>, paren: &Token) -> Result<Value, RuntimeError> {
        let arity = match callee {
            Value::Native(native) => native.arity,
            Value::Function(function) => function.arity(),
            Value::Class(class) => class.arity(),
            _ => return Err(RuntimeError::new(paren, "Can only call functions and classes.")),
        };
        if arguments.len() != arity {
            return Err(RuntimeError::new(
                paren,
                format!("Expected {} arguments but got {}.", arity, arguments.len()),
            ));
        }
        match callee {
            Value::Native(native) => Ok((native.function)(&arguments)),
            Value::Function(function) => function.call(self, arguments),
            Value::Class(class) => LoxClass::instantiate(class, self, arguments),
            _ => unreachable!("arity was checked for a non-callable value"),
        }
    }

    fn super_method(&mut self, id: ExprId, method: &Token) -> Result<Value, RuntimeError> {
        let depth = self.locals.get(&id).copied().expect("super is always resolved");
        let Value::Class(superclass) = environment::get_at(&self.environment, depth, "super") else {
            unreachable!("the super scope holds a class");
        };
        // "this" always lives one scope inside the scope that holds "super".
        let Value::Instance(instance) = environment::get_at(&self.environment, depth - 1, "this") else {
            unreachable!("the this scope holds an instance");
        };
        match superclass.find_method(&method.lexeme) {
            Some(found) => Ok(Value::Function(Rc::new(found.bind(instance)))),
            None => Err(RuntimeError::new(
                method,
                format!("Undefined property '{}'.", method.lexeme),
            )),
        }
    }

    fn look_up(&self, id: ExprId, name: &Token) -> Result<Value, RuntimeError> {
        match self.locals.get(&id).copied() {
            Some(depth) => Ok(environment::get_at(&self.environment, depth, &name.lexeme)),
            None => {
                let value = self.globals.borrow().get(name);
                value
            }
        }
    }
}

fn number_operand(operator: &Token, operand: &Value, message: &str) -> Result<f64, RuntimeError> {
    match operand {
        Value::Number(n) => Ok(*n),
        _ => Err(RuntimeError::new(operator, message)),
    }
}

/// The native clock(): seconds since the Unix epoch.
fn clock(_arguments: &[Value]) -> Value {
    let seconds = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs_f64())
        .unwrap_or(0.0);
    Value::Number(seconds)
}
