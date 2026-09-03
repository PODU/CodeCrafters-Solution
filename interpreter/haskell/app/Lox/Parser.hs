-- | A recursive descent parser: one function per grammar rule, from lowest
-- precedence (assignment) down to the tightest (primary). After an error it
-- skips ahead to the next statement, so one mistake doesn't hide the others.
module Lox.Parser
  ( parseExpression
  , parseProgram
  ) where

import Control.Monad (ap, liftM, unless, when)
import Lox.Ast
import Lox.Token

-- The parser monad: state (remaining tokens, previous token, next node id,
-- reported errors) plus an abort used for panic mode. The state survives an
-- abort, so errors reported before it are kept and recovery resumes from the
-- token where parsing stopped.

data PState = PState
  { psTokens :: [Token] -- never empty: the EOF token stays at the end
  , psPrevious :: Token
  , psNextId :: !Int
  , psErrors :: [String] -- newest first
  }

data ParseError = ParseError

newtype Parser a = Parser {runParser :: PState -> (Either ParseError a, PState)}

instance Functor Parser where
  fmap = liftM

instance Applicative Parser where
  pure x = Parser (\s -> (Right x, s))
  (<*>) = ap

instance Monad Parser where
  Parser m >>= k = Parser $ \s -> case m s of
    (Left err, s') -> (Left err, s')
    (Right x, s') -> runParser (k x) s'

abort :: Parser a
abort = Parser (\s -> (Left ParseError, s))

recover :: Parser a -> Parser a -> Parser a
recover (Parser m) handler = Parser $ \s -> case m s of
  (Left _, s') -> runParser handler s'
  ok -> ok

runWith :: Parser a -> [Token] -> (Either ParseError a, [String])
runWith p toks =
  let first = case toks of
        (t : _) -> t
        [] -> Token EOF "" TNone 1
      (result, final) = runParser p (PState toks first 0 [])
   in (result, reverse (psErrors final))

-- | For the parse and evaluate commands, where the input is one expression.
-- Trailing tokens are ignored. Nothing after a thrown parse error.
parseExpression :: [Token] -> (Maybe Expr, [String])
parseExpression toks = case runWith expression toks of
  (Right expr, errs) -> (Just expr, errs)
  (Left _, errs) -> (Nothing, errs)

parseProgram :: [Token] -> ([Stmt], [String])
parseProgram toks = case runWith (declarationsUntil isAtEnd) toks of
  (Right stmts, errs) -> (stmts, errs)
  (Left _, errs) -> ([], errs)

-- | Declarations until the condition holds; ones that failed to parse are dropped.
declarationsUntil :: Parser Bool -> Parser [Stmt]
declarationsUntil stop = loop []
  where
    loop acc = do
      done <- stop
      if done
        then return (reverse acc)
        else do
          decl <- declaration
          loop (maybe acc (: acc) decl)

declaration :: Parser (Maybe Stmt)
declaration = recover (Just <$> parseDecl) (synchronize >> return Nothing)
  where
    parseDecl = do
      isClass <- match [CLASS]
      if isClass
        then classDeclaration
        else do
          isFun <- match [FUN]
          if isFun
            then Function <$> function "function"
            else do
              isVar <- match [VAR]
              if isVar then varDeclaration else statement

classDeclaration :: Parser Stmt
classDeclaration = do
  name <- consume IDENTIFIER "Expect class name."
  hasSuper <- match [LESS]
  superclass <-
    if hasSuper
      then do
        _ <- consume IDENTIFIER "Expect superclass name."
        superName <- previous
        nodeId <- freshId
        return (Just (nodeId, superName))
      else return Nothing
  _ <- consume LEFT_BRACE "Expect '{' before class body."
  methods <- methodsLoop []
  _ <- consume RIGHT_BRACE "Expect '}' after class body."
  return (Class name superclass methods)
  where
    methodsLoop acc = do
      done <- atBlockEnd
      if done
        then return (reverse acc)
        else do
          method <- function "method"
          methodsLoop (method : acc)

function :: String -> Parser FunDecl
function kind = do
  name <- consume IDENTIFIER ("Expect " ++ kind ++ " name.")
  _ <- consume LEFT_PAREN ("Expect '(' after " ++ kind ++ " name.")
  noParams <- check RIGHT_PAREN
  params <- if noParams then return [] else paramLoop (0 :: Int) []
  _ <- consume RIGHT_PAREN "Expect ')' after parameters."
  _ <- consume LEFT_BRACE ("Expect '{' before " ++ kind ++ " body.")
  body <- block
  return (FunDecl name params body)
  where
    paramLoop count acc = do
      when (count >= maxArguments) $ do
        tok <- peek
        reportError tok "Can't have more than 255 parameters."
      param <- consume IDENTIFIER "Expect parameter name."
      more <- match [COMMA]
      if more
        then paramLoop (count + 1) (param : acc)
        else return (reverse (param : acc))

varDeclaration :: Parser Stmt
varDeclaration = do
  name <- consume IDENTIFIER "Expect variable name."
  hasInit <- match [EQUAL]
  initializer <- if hasInit then Just <$> expression else return Nothing
  _ <- consume SEMICOLON "Expect ';' after variable declaration."
  return (Var name initializer)

statement :: Parser Stmt
statement = do
  tok <- peek
  case tokType tok of
    FOR -> advance >> forStatement
    IF -> advance >> ifStatement
    PRINT -> do
      _ <- advance
      value <- expression
      _ <- consume SEMICOLON "Expect ';' after value."
      return (Print value)
    RETURN -> advance >> returnStatement
    WHILE -> do
      _ <- advance
      _ <- consume LEFT_PAREN "Expect '(' after 'while'."
      condition <- expression
      _ <- consume RIGHT_PAREN "Expect ')' after condition."
      While condition <$> statement
    LEFT_BRACE -> advance >> (Block <$> block)
    _ -> do
      expr <- expression
      _ <- consume SEMICOLON "Expect ';' after expression."
      return (Expression expr)

-- | There's no for loop at runtime. It becomes a while loop wrapped in a block.
forStatement :: Parser Stmt
forStatement = do
  _ <- consume LEFT_PAREN "Expect '(' after 'for'."
  noInit <- match [SEMICOLON]
  initializer <-
    if noInit
      then return Nothing
      else do
        isVar <- match [VAR]
        if isVar
          then Just <$> varDeclaration
          else do
            expr <- expression
            _ <- consume SEMICOLON "Expect ';' after expression."
            return (Just (Expression expr))
  noCondition <- check SEMICOLON
  condition <- if noCondition then return (Literal (LBool True)) else expression
  _ <- consume SEMICOLON "Expect ';' after loop condition."
  noIncrement <- check RIGHT_PAREN
  increment <- if noIncrement then return Nothing else Just <$> expression
  _ <- consume RIGHT_PAREN "Expect ')' after for clauses."
  body <- statement
  let withIncrement = maybe body (\inc -> Block [body, Expression inc]) increment
      loop = While condition withIncrement
  return (maybe loop (\ini -> Block [ini, loop]) initializer)

ifStatement :: Parser Stmt
ifStatement = do
  _ <- consume LEFT_PAREN "Expect '(' after 'if'."
  condition <- expression
  _ <- consume RIGHT_PAREN "Expect ')' after if condition."
  thenBranch <- statement
  -- An else belongs to the nearest if, which is what grabbing it right here does.
  hasElse <- match [ELSE]
  elseBranch <- if hasElse then Just <$> statement else return Nothing
  return (If condition thenBranch elseBranch)

returnStatement :: Parser Stmt
returnStatement = do
  keyword <- previous
  bare <- check SEMICOLON
  value <- if bare then return Nothing else Just <$> expression
  _ <- consume SEMICOLON "Expect ';' after return value."
  return (Return keyword value)

block :: Parser [Stmt]
block = do
  stmts <- declarationsUntil atBlockEnd
  _ <- consume RIGHT_BRACE "Expect '}' after block."
  return stmts

atBlockEnd :: Parser Bool
atBlockEnd = do
  closing <- check RIGHT_BRACE
  end <- isAtEnd
  return (closing || end)

expression :: Parser Expr
expression = assignment

assignment :: Parser Expr
assignment = do
  target <- orExpr
  isAssign <- match [EQUAL]
  if not isAssign
    then return target
    else do
      equals <- previous
      value <- assignment -- right associative: a = b = c
      -- We only learn this was an assignment after parsing the left side, so
      -- check it's something assignable. The error is reported, not thrown.
      case target of
        Variable _ name -> do
          nodeId <- freshId
          return (Assign nodeId name value)
        Get object name -> return (Set object name value)
        _ -> do
          reportError equals "Invalid assignment target."
          return target

orExpr :: Parser Expr
orExpr = leftAssoc [OR] andExpr Logical

andExpr :: Parser Expr
andExpr = leftAssoc [AND] equality Logical

equality :: Parser Expr
equality = leftAssoc [BANG_EQUAL, EQUAL_EQUAL] comparison Binary

comparison :: Parser Expr
comparison = leftAssoc [GREATER, GREATER_EQUAL, LESS, LESS_EQUAL] term Binary

term :: Parser Expr
term = leftAssoc [MINUS, PLUS] factor Binary

factor :: Parser Expr
factor = leftAssoc [SLASH, STAR] unary Binary

leftAssoc :: [TokenType] -> Parser Expr -> (Expr -> Token -> Expr -> Expr) -> Parser Expr
leftAssoc operators operand build = operand >>= loop
  where
    loop left = do
      found <- match operators
      if found
        then do
          op <- previous
          right <- operand
          loop (build left op right)
        else return left

unary :: Parser Expr
unary = do
  found <- match [BANG, MINUS]
  if found
    then do
      op <- previous
      Unary op <$> unary
    else call

call :: Parser Expr
call = primary >>= loop
  where
    loop expr = do
      isCall <- match [LEFT_PAREN]
      if isCall
        then finishCall expr >>= loop
        else do
          isDot <- match [DOT]
          if isDot
            then do
              name <- consume IDENTIFIER "Expect property name after '.'."
              loop (Get expr name)
            else return expr

finishCall :: Expr -> Parser Expr
finishCall callee = do
  noArgs <- check RIGHT_PAREN
  args <- if noArgs then return [] else argLoop (0 :: Int) []
  paren <- consume RIGHT_PAREN "Expect ')' after arguments."
  return (Call callee paren args)
  where
    argLoop count acc = do
      when (count >= maxArguments) $ do
        tok <- peek
        reportError tok "Can't have more than 255 arguments."
      arg <- expression
      more <- match [COMMA]
      if more
        then argLoop (count + 1) (arg : acc)
        else return (reverse (arg : acc))

primary :: Parser Expr
primary = do
  tok <- peek
  case tokType tok of
    FALSE -> advance >> return (Literal (LBool False))
    TRUE -> advance >> return (Literal (LBool True))
    NIL -> advance >> return (Literal LNil)
    NUMBER -> advance >> return (Literal (tokenValue tok))
    STRING -> advance >> return (Literal (tokenValue tok))
    SUPER -> do
      keyword <- advance
      _ <- consume DOT "Expect '.' after 'super'."
      method <- consume IDENTIFIER "Expect superclass method name."
      nodeId <- freshId
      return (Super nodeId keyword method)
    THIS -> do
      keyword <- advance
      nodeId <- freshId
      return (This nodeId keyword)
    IDENTIFIER -> do
      name <- advance
      nodeId <- freshId
      return (Variable nodeId name)
    LEFT_PAREN -> do
      _ <- advance
      inner <- expression
      _ <- consume RIGHT_PAREN "Expect ')' after expression."
      return (Grouping inner)
    _ -> do
      reportError tok "Expect expression."
      abort

tokenValue :: Token -> LitValue
tokenValue tok = case tokLiteral tok of
  TNumber n -> LNum n
  TString s -> LStr s
  TNone -> LNil

maxArguments :: Int
maxArguments = 255

peek :: Parser Token
peek = Parser (\s -> (Right (currentToken s), s))

currentToken :: PState -> Token
currentToken s = case psTokens s of
  (t : _) -> t
  [] -> psPrevious s

previous :: Parser Token
previous = Parser (\s -> (Right (psPrevious s), s))

isAtEnd :: Parser Bool
isAtEnd = do
  tok <- peek
  return (tokType tok == EOF)

-- | Moves past the current token (never past EOF) and returns the previous token.
advance :: Parser Token
advance = Parser $ \s -> case psTokens s of
  (t : rest) | tokType t /= EOF -> (Right t, s {psTokens = rest, psPrevious = t})
  _ -> (Right (psPrevious s), s)

check :: TokenType -> Parser Bool
check ty = do
  tok <- peek
  return (tokType tok /= EOF && tokType tok == ty)

match :: [TokenType] -> Parser Bool
match [] = return False
match (ty : others) = do
  found <- check ty
  if found
    then advance >> return True
    else match others

consume :: TokenType -> String -> Parser Token
consume ty message = do
  found <- check ty
  if found
    then advance
    else do
      tok <- peek
      reportError tok message
      abort

reportError :: Token -> String -> Parser ()
reportError tok message =
  Parser (\s -> (Right (), s {psErrors = formatTokenError tok message : psErrors s}))

freshId :: Parser Int
freshId = Parser (\s -> (Right (psNextId s), s {psNextId = psNextId s + 1}))

-- | Skips tokens until we're probably at the start of a fresh statement.
synchronize :: Parser ()
synchronize = advance >> loop
  where
    loop = do
      end <- isAtEnd
      unless end $ do
        prev <- previous
        unless (tokType prev == SEMICOLON) $ do
          tok <- peek
          unless (tokType tok `elem` [CLASS, FUN, VAR, FOR, IF, WHILE, PRINT, RETURN]) $
            advance >> loop
