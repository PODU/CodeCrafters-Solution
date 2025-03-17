use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;

use crate::interpreter::RuntimeError;
use crate::token::Token;
use crate::value::Value;

pub type Env = Rc<RefCell<Environment>>;

/// One scope's variables, plus a link to the scope around it.
pub struct Environment {
    pub enclosing: Option<Env>,
    values: HashMap<String, Value>,
}

impl Environment {
    pub fn new(enclosing: Option<Env>) -> Env {
        Rc::new(RefCell::new(Environment {
            enclosing,
            values: HashMap::new(),
        }))
    }

    /// Redefining is fine. At the top level, var a = 1; var a = 2; is allowed.
    pub fn define(&mut self, name: &str, value: Value) {
        self.values.insert(name.to_string(), value);
    }

    /// Only used for globals. Locals are found by distance, through get_at.
    pub fn get(&self, name: &Token) -> Result<Value, RuntimeError> {
        if let Some(value) = self.values.get(&*name.lexeme) {
            return Ok(value.clone());
        }
        match &self.enclosing {
            Some(enclosing) => {
                let value = enclosing.borrow().get(name);
                value
            }
            None => Err(undefined_variable(name)),
        }
    }

    pub fn assign(&mut self, name: &Token, value: Value) -> Result<(), RuntimeError> {
        if let Some(slot) = self.values.get_mut(&*name.lexeme) {
            *slot = value;
            return Ok(());
        }
        match &self.enclosing {
            Some(enclosing) => {
                let result = enclosing.borrow_mut().assign(name, value);
                result
            }
            None => Err(undefined_variable(name)),
        }
    }
}

/// The environment `distance` scopes out from `env`.
fn ancestor(env: &Env, distance: usize) -> Env {
    let mut current = Rc::clone(env);
    for _ in 0..distance {
        let next = current
            .borrow()
            .enclosing
            .clone()
            .expect("resolved depth is deeper than the scope chain");
        current = next;
    }
    current
}

pub fn get_at(env: &Env, distance: usize, name: &str) -> Value {
    let scope = ancestor(env, distance);
    let value = scope.borrow().values.get(name).cloned();
    value.unwrap_or(Value::Nil)
}

pub fn assign_at(env: &Env, distance: usize, name: &str, value: Value) {
    let scope = ancestor(env, distance);
    scope.borrow_mut().define(name, value);
}

fn undefined_variable(name: &Token) -> RuntimeError {
    RuntimeError::new(name, format!("Undefined variable '{}'.", name.lexeme))
}
