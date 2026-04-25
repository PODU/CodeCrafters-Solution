import fs from "fs";
import { Scanner } from "./scanner.ts";
import { Parser } from "./parser.ts";
import { Reporter } from "./reporter.ts";
import { Resolver } from "./resolver.ts";
import { Interpreter, stringify } from "./interpreter.ts";
import { RuntimeError } from "./runtimeError.ts";
import { Output, eprintln } from "./output.ts";
import { printAst } from "./astPrinter.ts";
import { compact, describeLiteral } from "./numbers.ts";

// Same exit codes as the book's jlox, which got them from sysexits.h.
const SYNTAX_ERROR = 65;
const RUNTIME_ERROR = 70;

function tokenize(source: string, out: Output): number {
  const reporter = new Reporter();
  for (const token of new Scanner(source, reporter).scanTokens()) {
    out.println(token.type + " " + token.lexeme + " " + describeLiteral(token.literal));
  }
  return reporter.hadError ? SYNTAX_ERROR : 0;
}

function parse(source: string, out: Output): number {
  const reporter = new Reporter();
  const expression = new Parser(new Scanner(source, reporter).scanTokens(), reporter).parseExpression();
  if (reporter.hadError || expression === null) {
    return SYNTAX_ERROR;
  }
  out.println(printAst(expression));
  return 0;
}

function evaluate(source: string, out: Output): number {
  const reporter = new Reporter();
  const expression = new Parser(new Scanner(source, reporter).scanTokens(), reporter).parseExpression();
  if (reporter.hadError || expression === null) {
    return SYNTAX_ERROR;
  }
  try {
    const value = new Interpreter(out).evaluate(expression);
    out.println(typeof value === "number" ? compact(value) : stringify(value));
    return 0;
  } catch (error) {
    if (error instanceof RuntimeError) {
      reporter.runtimeError(error);
      return RUNTIME_ERROR;
    }
    throw error;
  }
}

function run(source: string, out: Output): number {
  const reporter = new Reporter();
  const program = new Parser(new Scanner(source, reporter).scanTokens(), reporter).parseProgram();
  if (reporter.hadError) {
    return SYNTAX_ERROR;
  }

  const interpreter = new Interpreter(out);
  new Resolver(interpreter, reporter).resolve(program);
  if (reporter.hadError) {
    return SYNTAX_ERROR;
  }

  try {
    interpreter.execute(program);
    return 0;
  } catch (error) {
    if (error instanceof RuntimeError) {
      out.flush(); // whatever the program printed before failing still belongs on screen first
      reporter.runtimeError(error);
      return RUNTIME_ERROR;
    }
    throw error;
  }
}

function main(): number {
  const args = process.argv.slice(2);
  if (args.length < 2) {
    eprintln("Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>");
    return 1;
  }

  let source: string;
  try {
    source = fs.readFileSync(args[1], "utf8");
  } catch (error) {
    eprintln("Error reading file: " + (error as Error).message);
    return 1;
  }

  // Output is buffered, so it's written with fs.writeSync before we exit.
  const out = new Output();
  try {
    switch (args[0]) {
      case "tokenize": return tokenize(source, out);
      case "parse": return parse(source, out);
      case "evaluate": return evaluate(source, out);
      case "run": return run(source, out);
      default:
        eprintln("Unknown command: " + args[0]);
        return 1;
    }
  } finally {
    out.flush();
  }
}

process.exit(main());
