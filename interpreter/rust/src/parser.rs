//! A recursive descent parser: one method per grammar rule, from lowest
//! precedence (assignment) down to the tightest (primary). After an error it
//! skips ahead to the next statement, so one mistake doesn't hide the others.

use std::rc::Rc;

use crate::ast::{ClassDecl, Expr, ExprId, FunctionDecl, LiteralValue, Stmt, Superclass};
use crate::reporter::Reporter;
use crate::token::{Token, TokenLiteral, TokenType as T};

const MAX_ARGUMENTS: usize = 255;

/// The error has already been reported when one of these exists; it only unwinds.
struct ParseError;

type ParseResult<V> = Result<V, ParseError>;

pub struct Parser<'a> {
    tokens: Vec<Token>,
    reporter: &'a mut Reporter,
    current: usize,
    next_id: ExprId,
}

impl<'a> Parser<'a> {
    pub fn new(tokens: Vec<Token>, reporter: &'a mut Reporter) -> Self {
        Parser {
            tokens,
            reporter,
            current: 0,
            next_id: 0,
        }
    }

    /// For the parse and evaluate commands, where the input is one expression. None after an error.
    pub fn parse_expression(&mut self) -> Option<Expr> {
        self.expression().ok()
    }

    pub fn parse_program(&mut self) -> Vec<Stmt> {
        let mut statements = Vec::new();
        while !self.is_at_end() {
            if let Some(statement) = self.declaration() {
                statements.push(statement);
            }
        }
        statements
    }

    fn declaration(&mut self) -> Option<Stmt> {
        let result = if self.matches(&[T::Class]) {
            self.class_declaration()
        } else if self.matches(&[T::Fun]) {
            self.function("function").map(Stmt::Function)
        } else if self.matches(&[T::Var]) {
            self.var_declaration()
        } else {
            self.statement()
        };
        match result {
            Ok(statement) => Some(statement),
            Err(ParseError) => {
                self.synchronize();
                None
            }
        }
    }

    fn class_declaration(&mut self) -> ParseResult<Stmt> {
        let name = self.consume(T::Identifier, "Expect class name.")?;
        let superclass = if self.matches(&[T::Less]) {
            let superclass_name = self.consume(T::Identifier, "Expect superclass name.")?;
            Some(Superclass {
                id: self.new_id(),
                name: superclass_name,
            })
        } else {
            None
        };

        self.consume(T::LeftBrace, "Expect '{' before class body.")?;
        let mut methods = Vec::new();
        while !self.check(T::RightBrace) && !self.is_at_end() {
            methods.push(self.function("method")?);
        }
        self.consume(T::RightBrace, "Expect '}' after class body.")?;
        Ok(Stmt::Class(ClassDecl {
            name,
            superclass,
            methods,
        }))
    }

    fn function(&mut self, kind: &str) -> ParseResult<Rc<FunctionDecl>> {
        let name = self.consume(T::Identifier, &format!("Expect {kind} name."))?;
        self.consume(T::LeftParen, &format!("Expect '(' after {kind} name."))?;
        let mut params = Vec::new();
        if !self.check(T::RightParen) {
            loop {
                if params.len() >= MAX_ARGUMENTS {
                    // Reported, but not thrown: parsing carries on.
                    self.error_at_current("Can't have more than 255 parameters.");
                }
                params.push(self.consume(T::Identifier, "Expect parameter name.")?);
                if !self.matches(&[T::Comma]) {
                    break;
                }
            }
        }
        self.consume(T::RightParen, "Expect ')' after parameters.")?;
        self.consume(T::LeftBrace, &format!("Expect '{{' before {kind} body."))?;
        let body = self.block()?;
        Ok(Rc::new(FunctionDecl { name, params, body }))
    }

    fn var_declaration(&mut self) -> ParseResult<Stmt> {
        let name = self.consume(T::Identifier, "Expect variable name.")?;
        let initializer = if self.matches(&[T::Equal]) {
            Some(self.expression()?)
        } else {
            None
        };
        self.consume(T::Semicolon, "Expect ';' after variable declaration.")?;
        Ok(Stmt::Var { name, initializer })
    }

    fn statement(&mut self) -> ParseResult<Stmt> {
        if self.matches(&[T::For]) {
            return self.for_statement();
        }
        if self.matches(&[T::If]) {
            return self.if_statement();
        }
        if self.matches(&[T::Print]) {
            let value = self.expression()?;
            self.consume(T::Semicolon, "Expect ';' after value.")?;
            return Ok(Stmt::Print(value));
        }
        if self.matches(&[T::Return]) {
            return self.return_statement();
        }
        if self.matches(&[T::While]) {
            self.consume(T::LeftParen, "Expect '(' after 'while'.")?;
            let condition = self.expression()?;
            self.consume(T::RightParen, "Expect ')' after condition.")?;
            let body = self.statement()?;
            return Ok(Stmt::While {
                condition,
                body: Box::new(body),
            });
        }
        if self.matches(&[T::LeftBrace]) {
            return Ok(Stmt::Block(self.block()?));
        }
        let expression = self.expression()?;
        self.consume(T::Semicolon, "Expect ';' after expression.")?;
        Ok(Stmt::Expression(expression))
    }

    /// There's no for loop at runtime. It becomes a while loop wrapped in a block.
    fn for_statement(&mut self) -> ParseResult<Stmt> {
        self.consume(T::LeftParen, "Expect '(' after 'for'.")?;
        let initializer = if self.matches(&[T::Semicolon]) {
            None
        } else if self.matches(&[T::Var]) {
            Some(self.var_declaration()?)
        } else {
            let expression = self.expression()?;
            self.consume(T::Semicolon, "Expect ';' after expression.")?;
            Some(Stmt::Expression(expression))
        };

        let condition = if self.check(T::Semicolon) {
            Expr::Literal(LiteralValue::Bool(true))
        } else {
            self.expression()?
        };
        self.consume(T::Semicolon, "Expect ';' after loop condition.")?;
        let increment = if self.check(T::RightParen) {
            None
        } else {
            Some(self.expression()?)
        };
        self.consume(T::RightParen, "Expect ')' after for clauses.")?;

        let mut body = self.statement()?;
        if let Some(increment) = increment {
            body = Stmt::Block(vec![body, Stmt::Expression(increment)]);
        }
        let loop_statement = Stmt::While {
            condition,
            body: Box::new(body),
        };
        Ok(match initializer {
            Some(initializer) => Stmt::Block(vec![initializer, loop_statement]),
            None => loop_statement,
        })
    }

    fn if_statement(&mut self) -> ParseResult<Stmt> {
        self.consume(T::LeftParen, "Expect '(' after 'if'.")?;
        let condition = self.expression()?;
        self.consume(T::RightParen, "Expect ')' after if condition.")?;
        let then_branch = Box::new(self.statement()?);
        // An else belongs to the nearest if, which is what grabbing it right here does.
        let else_branch = if self.matches(&[T::Else]) {
            Some(Box::new(self.statement()?))
        } else {
            None
        };
        Ok(Stmt::If {
            condition,
            then_branch,
            else_branch,
        })
    }

    fn return_statement(&mut self) -> ParseResult<Stmt> {
        let keyword = self.previous();
        let value = if self.check(T::Semicolon) {
            None
        } else {
            Some(self.expression()?)
        };
        self.consume(T::Semicolon, "Expect ';' after return value.")?;
        Ok(Stmt::Return { keyword, value })
    }

    fn block(&mut self) -> ParseResult<Vec<Stmt>> {
        let mut statements = Vec::new();
        while !self.check(T::RightBrace) && !self.is_at_end() {
            if let Some(statement) = self.declaration() {
                statements.push(statement);
            }
        }
        self.consume(T::RightBrace, "Expect '}' after block.")?;
        Ok(statements)
    }

    fn expression(&mut self) -> ParseResult<Expr> {
        self.assignment()
    }

    fn assignment(&mut self) -> ParseResult<Expr> {
        let target = self.logic_or()?;
        if self.matches(&[T::Equal]) {
            let equals = self.previous();
            let value = Box::new(self.assignment()?); // right associative: a = b = c
            // We only learn this was an assignment after parsing the left side, so check it's assignable.
            return Ok(match target {
                Expr::Variable { name, .. } => Expr::Assign {
                    id: self.new_id(),
                    name,
                    value,
                },
                Expr::Get { object, name } => Expr::Set {
                    object,
                    name,
                    value,
                },
                other => {
                    // Reported, but not thrown: the left side stands as the expression.
                    self.error(&equals, "Invalid assignment target.");
                    other
                }
            });
        }
        Ok(target)
    }

    fn logic_or(&mut self) -> ParseResult<Expr> {
        let mut expr = self.logic_and()?;
        while self.matches(&[T::Or]) {
            let operator = self.previous();
            let right = self.logic_and()?;
            expr = Expr::Logical {
                left: Box::new(expr),
                operator,
                right: Box::new(right),
            };
        }
        Ok(expr)
    }

    fn logic_and(&mut self) -> ParseResult<Expr> {
        let mut expr = self.equality()?;
        while self.matches(&[T::And]) {
            let operator = self.previous();
            let right = self.equality()?;
            expr = Expr::Logical {
                left: Box::new(expr),
                operator,
                right: Box::new(right),
            };
        }
        Ok(expr)
    }

    fn equality(&mut self) -> ParseResult<Expr> {
        let mut expr = self.comparison()?;
        while self.matches(&[T::BangEqual, T::EqualEqual]) {
            let operator = self.previous();
            let right = self.comparison()?;
            expr = binary(expr, operator, right);
        }
        Ok(expr)
    }

    fn comparison(&mut self) -> ParseResult<Expr> {
        let mut expr = self.term()?;
        while self.matches(&[T::Greater, T::GreaterEqual, T::Less, T::LessEqual]) {
            let operator = self.previous();
            let right = self.term()?;
            expr = binary(expr, operator, right);
        }
        Ok(expr)
    }

    fn term(&mut self) -> ParseResult<Expr> {
        let mut expr = self.factor()?;
        while self.matches(&[T::Minus, T::Plus]) {
            let operator = self.previous();
            let right = self.factor()?;
            expr = binary(expr, operator, right);
        }
        Ok(expr)
    }

    fn factor(&mut self) -> ParseResult<Expr> {
        let mut expr = self.unary()?;
        while self.matches(&[T::Slash, T::Star]) {
            let operator = self.previous();
            let right = self.unary()?;
            expr = binary(expr, operator, right);
        }
        Ok(expr)
    }

    fn unary(&mut self) -> ParseResult<Expr> {
        if self.matches(&[T::Bang, T::Minus]) {
            let operator = self.previous();
            let right = self.unary()?;
            return Ok(Expr::Unary {
                operator,
                right: Box::new(right),
            });
        }
        self.call()
    }

    fn call(&mut self) -> ParseResult<Expr> {
        let mut expr = self.primary()?;
        loop {
            if self.matches(&[T::LeftParen]) {
                expr = self.finish_call(expr)?;
            } else if self.matches(&[T::Dot]) {
                let name = self.consume(T::Identifier, "Expect property name after '.'.")?;
                expr = Expr::Get {
                    object: Box::new(expr),
                    name,
                };
            } else {
                return Ok(expr);
            }
        }
    }

    fn finish_call(&mut self, callee: Expr) -> ParseResult<Expr> {
        let mut arguments = Vec::new();
        if !self.check(T::RightParen) {
            loop {
                if arguments.len() >= MAX_ARGUMENTS {
                    // Reported, but not thrown: parsing carries on.
                    self.error_at_current("Can't have more than 255 arguments.");
                }
                arguments.push(self.expression()?);
                if !self.matches(&[T::Comma]) {
                    break;
                }
            }
        }
        let paren = self.consume(T::RightParen, "Expect ')' after arguments.")?;
        Ok(Expr::Call {
            callee: Box::new(callee),
            paren,
            arguments,
        })
    }

    fn primary(&mut self) -> ParseResult<Expr> {
        if self.matches(&[T::False]) {
            return Ok(Expr::Literal(LiteralValue::Bool(false)));
        }
        if self.matches(&[T::True]) {
            return Ok(Expr::Literal(LiteralValue::Bool(true)));
        }
        if self.matches(&[T::Nil]) {
            return Ok(Expr::Literal(LiteralValue::Nil));
        }
        if self.matches(&[T::Number, T::Str]) {
            let token = self.previous();
            let value = match token.literal {
                TokenLiteral::Number(number) => LiteralValue::Number(number),
                TokenLiteral::Str(text) => LiteralValue::Str(text),
                TokenLiteral::None => LiteralValue::Nil,
            };
            return Ok(Expr::Literal(value));
        }
        if self.matches(&[T::Super]) {
            let keyword = self.previous();
            self.consume(T::Dot, "Expect '.' after 'super'.")?;
            let method = self.consume(T::Identifier, "Expect superclass method name.")?;
            return Ok(Expr::Super {
                id: self.new_id(),
                keyword,
                method,
            });
        }
        if self.matches(&[T::This]) {
            let keyword = self.previous();
            return Ok(Expr::This {
                id: self.new_id(),
                keyword,
            });
        }
        if self.matches(&[T::Identifier]) {
            let name = self.previous();
            return Ok(Expr::Variable {
                id: self.new_id(),
                name,
            });
        }
        if self.matches(&[T::LeftParen]) {
            let expr = self.expression()?;
            self.consume(T::RightParen, "Expect ')' after expression.")?;
            return Ok(Expr::Grouping(Box::new(expr)));
        }
        Err(self.error_at_current("Expect expression."))
    }

    fn new_id(&mut self) -> ExprId {
        self.next_id += 1;
        self.next_id
    }

    fn matches(&mut self, kinds: &[T]) -> bool {
        for &kind in kinds {
            if self.check(kind) {
                self.advance();
                return true;
            }
        }
        false
    }

    fn consume(&mut self, kind: T, message: &str) -> ParseResult<Token> {
        if self.check(kind) {
            return Ok(self.advance());
        }
        Err(self.error_at_current(message))
    }

    fn check(&self, kind: T) -> bool {
        !self.is_at_end() && self.peek().kind == kind
    }

    fn advance(&mut self) -> Token {
        if !self.is_at_end() {
            self.current += 1;
        }
        self.previous()
    }

    fn is_at_end(&self) -> bool {
        self.peek().kind == T::Eof
    }

    fn peek(&self) -> &Token {
        &self.tokens[self.current]
    }

    fn previous(&self) -> Token {
        self.tokens[self.current - 1].clone()
    }

    /// Reports the error and hands back a ParseError, for the caller to return if it needs to unwind.
    fn error(&mut self, token: &Token, message: &str) -> ParseError {
        self.reporter.error_token(token, message);
        ParseError
    }

    fn error_at_current(&mut self, message: &str) -> ParseError {
        let token = self.peek().clone();
        self.error(&token, message)
    }

    /// Skips tokens until we're probably at the start of a fresh statement.
    fn synchronize(&mut self) {
        self.advance();
        while !self.is_at_end() {
            if self.tokens[self.current - 1].kind == T::Semicolon {
                return;
            }
            match self.peek().kind {
                T::Class | T::Fun | T::Var | T::For | T::If | T::While | T::Print | T::Return => return,
                _ => {
                    self.advance();
                }
            }
        }
    }
}

fn binary(left: Expr, operator: Token, right: Expr) -> Expr {
    Expr::Binary {
        left: Box::new(left),
        operator,
        right: Box::new(right),
    }
}
