import fs from "fs";
import { Output, eprintln } from "./output.js";
import { Reporter } from "./reporter.js";
import { Scanner } from "./scanner.js";
import { Parser } from "./parser.js";
import { Resolver } from "./resolver.js";
import { Interpreter, stringify } from "./interpreter.js";
import { RuntimeError } from "./errors.js";
import { printAst } from "./astPrinter.js";
import { compact, describeLiteral } from "./numbers.js";

// Same exit codes as the book's jlox, which got them from sysexits.h.
const SYNTAX_ERROR = 65;
const RUNTIME_ERROR = 70;

function tokenize(source, out) {
  const reporter = new Reporter();
  for (const token of new Scanner(source, reporter).scanTokens()) {
    out.println(`${token.type} ${token.lexeme} ${describeLiteral(token.literal)}`);
  }
  return reporter.hadError ? SYNTAX_ERROR : 0;
}

function parse(source, out) {
  const reporter = new Reporter();
  const expression = new Parser(new Scanner(source, reporter).scanTokens(), reporter).parseExpression();
  if (reporter.hadError) return SYNTAX_ERROR;
  out.println(printAst(expression));
  return 0;
}

function evaluate(source, out) {
  const reporter = new Reporter();
  const expression = new Parser(new Scanner(source, reporter).scanTokens(), reporter).parseExpression();
  if (reporter.hadError) return SYNTAX_ERROR;
  try {
    const value = new Interpreter(out).evaluate(expression);
    out.println(typeof value === "number" ? compact(value) : stringify(value));
    return 0;
  } catch (error) {
    if (!(error instanceof RuntimeError)) throw error;
    reporter.runtimeError(error);
    return RUNTIME_ERROR;
  }
}

function run(source, out) {
  const reporter = new Reporter();
  const program = new Parser(new Scanner(source, reporter).scanTokens(), reporter).parseProgram();
  if (reporter.hadError) return SYNTAX_ERROR;

  const interpreter = new Interpreter(out);
  new Resolver(interpreter, reporter).resolve(program);
  if (reporter.hadError) return SYNTAX_ERROR;

  try {
    interpreter.execute(program);
    return 0;
  } catch (error) {
    if (!(error instanceof RuntimeError)) throw error;
    out.flush(); // whatever the program printed before failing still belongs on screen first
    reporter.runtimeError(error);
    return RUNTIME_ERROR;
  }
}

function main(args) {
  if (args.length < 2) {
    eprintln("Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>");
    return 1;
  }

  let source;
  try {
    source = fs.readFileSync(args[1], "utf8");
  } catch (error) {
    eprintln("Error reading file: " + error.message);
    return 1;
  }

  const commands = { tokenize, parse, evaluate, run };
  const command = Object.hasOwn(commands, args[0]) ? commands[args[0]] : null;
  if (command === null) {
    eprintln("Unknown command: " + args[0]);
    return 1;
  }

  const out = new Output();
  try {
    return command(source, out);
  } finally {
    out.flush();
  }
}

process.exit(main(process.argv.slice(2)));
