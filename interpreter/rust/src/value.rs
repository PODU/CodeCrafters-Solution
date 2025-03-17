use std::cell::RefCell;
use std::collections::HashMap;
use std::fmt;
use std::rc::Rc;

use crate::ast::FunctionDecl;
use crate::environment::{self, Env, Environment};
use crate::interpreter::{Interpreter, RuntimeError, Unwind};
use crate::numbers;
use crate::token::Token;

#[derive(Clone)]
pub enum Value {
    Nil,
    Bool(bool),
    Number(f64),
    Str(Rc<str>),
    Native(Rc<NativeFunction>),
    Function(Rc<LoxFunction>),
    Class(Rc<LoxClass>),
    Instance(Rc<LoxInstance>),
}

impl Value {
    /// Only false and nil are falsey. Everything else, including 0 and "", is true.
    pub fn is_truthy(&self) -> bool {
        !matches!(self, Value::Nil | Value::Bool(false))
    }

    /// Lox equality: values of different types are never equal, numbers compare as
    /// IEEE doubles (-0 == 0, NaN != NaN), and objects compare by identity.
    pub fn equals(&self, other: &Value) -> bool {
        match (self, other) {
            (Value::Nil, Value::Nil) => true,
            (Value::Bool(a), Value::Bool(b)) => a == b,
            (Value::Number(a), Value::Number(b)) => a == b,
            (Value::Str(a), Value::Str(b)) => a == b,
            (Value::Native(a), Value::Native(b)) => Rc::ptr_eq(a, b),
            (Value::Function(a), Value::Function(b)) => Rc::ptr_eq(a, b),
            (Value::Class(a), Value::Class(b)) => Rc::ptr_eq(a, b),
            (Value::Instance(a), Value::Instance(b)) => Rc::ptr_eq(a, b),
            _ => false,
        }
    }
}

/// How print shows a value. Numbers use the plain format (never an exponent).
impl fmt::Display for Value {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Value::Nil => f.write_str("nil"),
            Value::Bool(b) => write!(f, "{b}"),
            Value::Number(n) => f.write_str(&numbers::plain(*n)),
            Value::Str(s) => f.write_str(s),
            Value::Native(_) => f.write_str("<native fn>"),
            Value::Function(function) => write!(f, "<fn {}>", function.declaration.name.lexeme),
            Value::Class(class) => f.write_str(&class.name),
            Value::Instance(instance) => write!(f, "{} instance", instance.class.name),
        }
    }
}

/// A function implemented in Rust, like clock.
pub struct NativeFunction {
    pub arity: usize,
    pub function: fn(&[Value]) -> Value,
}

pub struct LoxFunction {
    pub declaration: Rc<FunctionDecl>,
    closure: Env,
    is_initializer: bool,
}

impl LoxFunction {
    pub fn new(declaration: Rc<FunctionDecl>, closure: Env, is_initializer: bool) -> Self {
        LoxFunction {
            declaration,
            closure,
            is_initializer,
        }
    }

    /// A copy of this method with "this" pointing at the given instance.
    pub fn bind(&self, instance: Rc<LoxInstance>) -> LoxFunction {
        let scope = Environment::new(Some(Rc::clone(&self.closure)));
        scope.borrow_mut().define("this", Value::Instance(instance));
        LoxFunction::new(Rc::clone(&self.declaration), scope, self.is_initializer)
    }

    pub fn arity(&self) -> usize {
        self.declaration.params.len()
    }

    pub fn call(&self, interpreter: &mut Interpreter, arguments: Vec<Value>) -> Result<Value, RuntimeError> {
        let scope = Environment::new(Some(Rc::clone(&self.closure)));
        {
            let mut scope = scope.borrow_mut();
            for (param, argument) in self.declaration.params.iter().zip(arguments) {
                scope.define(&param.lexeme, argument);
            }
        }

        let returned = match interpreter.execute_block(&self.declaration.body, scope) {
            Ok(()) => Value::Nil,
            Err(Unwind::Return(value)) => value,
            Err(Unwind::Error(error)) => return Err(error),
        };
        if self.is_initializer {
            // init always hands back the instance, even after a bare "return;".
            Ok(environment::get_at(&self.closure, 0, "this"))
        } else {
            Ok(returned)
        }
    }
}

pub struct LoxClass {
    pub name: String,
    superclass: Option<Rc<LoxClass>>,
    methods: HashMap<String, Rc<LoxFunction>>,
}

impl LoxClass {
    pub fn new(name: String, superclass: Option<Rc<LoxClass>>, methods: HashMap<String, Rc<LoxFunction>>) -> Self {
        LoxClass {
            name,
            superclass,
            methods,
        }
    }

    /// Looks in this class first, then up the chain of superclasses.
    pub fn find_method(&self, name: &str) -> Option<Rc<LoxFunction>> {
        if let Some(method) = self.methods.get(name) {
            return Some(Rc::clone(method));
        }
        match &self.superclass {
            Some(superclass) => superclass.find_method(name),
            None => None,
        }
    }

    pub fn arity(&self) -> usize {
        match self.find_method("init") {
            Some(initializer) => initializer.arity(),
            None => 0,
        }
    }

    /// Calling a class makes an instance and runs init, if there is one, with the arguments.
    pub fn instantiate(
        class: &Rc<LoxClass>,
        interpreter: &mut Interpreter,
        arguments: Vec<Value>,
    ) -> Result<Value, RuntimeError> {
        let instance = Rc::new(LoxInstance {
            class: Rc::clone(class),
            fields: RefCell::new(HashMap::new()),
        });
        if let Some(initializer) = class.find_method("init") {
            initializer.bind(Rc::clone(&instance)).call(interpreter, arguments)?;
        }
        Ok(Value::Instance(instance))
    }
}

pub struct LoxInstance {
    class: Rc<LoxClass>,
    fields: RefCell<HashMap<String, Value>>,
}

impl LoxInstance {
    /// Fields win over methods, so a field can shadow a method of the same name.
    pub fn get(instance: &Rc<LoxInstance>, name: &Token) -> Result<Value, RuntimeError> {
        let field = instance.fields.borrow().get(&*name.lexeme).cloned();
        if let Some(value) = field {
            return Ok(value);
        }
        if let Some(method) = instance.class.find_method(&name.lexeme) {
            return Ok(Value::Function(Rc::new(method.bind(Rc::clone(instance)))));
        }
        Err(RuntimeError::new(name, format!("Undefined property '{}'.", name.lexeme)))
    }

    pub fn set(&self, name: &Token, value: Value) {
        self.fields.borrow_mut().insert(name.lexeme.to_string(), value);
    }
}
