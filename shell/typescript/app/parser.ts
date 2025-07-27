// Turns a line into commands: quotes, escapes, $VAR expansion and the |, & and >
// operators, in one pass. Expansion happens here because word splitting depends on
// the quotes around a value.

export interface Redirection {
  fd: 1 | 2;
  target: string;
  append: boolean;
}

export interface Command {
  argv: string[];
  redirections: Redirection[];
}

export interface ParsedLine {
  commands: Command[];
  background: boolean;
}

export class ShellSyntaxError extends Error {
  readonly token: string;

  constructor(token: string) {
    super(`syntax error near unexpected token \`${token}'`);
    this.token = token;
  }
}

const isNameChar = (c: string) => /[A-Za-z0-9_]/.test(c);
const isSpace = (c: string) => /\s/.test(c);

export function isValidName(name: string): boolean {
  return /^[A-Za-z_][A-Za-z0-9_]*$/.test(name);
}

export type Lookup = (name: string) => string | undefined;

export function parse(input: string, lookup: Lookup): ParsedLine {
  let pos = 0;
  let word = "";
  let inWord = false;
  let plain = true; // the current word has no quotes, escapes or expansions
  const commands: Command[] = [];
  let current: Command = { argv: [], redirections: [] };
  let hasContent = false;
  let expectingTarget = false;
  let targetFd: 1 | 2 = 1;
  let targetAppend = false;
  let background = false;

  const startWord = () => {
    if (!inWord) {
      inWord = true;
      plain = true;
    }
    hasContent = true;
  };
  const startQuotedWord = () => {
    startWord();
    plain = false;
  };
  const endWord = () => {
    if (!inWord) return;
    if (expectingTarget) {
      current.redirections.push({ fd: targetFd, target: word, append: targetAppend });
      expectingTarget = false;
    } else {
      current.argv.push(word);
    }
    word = "";
    inWord = false;
  };
  const endCommand = () => {
    commands.push(current);
    current = { argv: [], redirections: [] };
    hasContent = false;
  };

  // $NAME and ${NAME}. Anything else starting with $ is just a dollar sign.
  const expansion = (quoted: boolean) => {
    let start: number;
    let end: number;
    let next: number;
    if (input[pos + 1] === "{") {
      start = pos + 2;
      end = input.indexOf("}", start);
      next = end + 1;
    } else {
      start = end = pos + 1;
      while (end < input.length && isNameChar(input[end])) end++;
      next = end;
    }
    if (end < 0 || !isValidName(input.slice(start, end))) {
      if (!quoted) startWord();
      word += "$";
      pos++;
      return;
    }
    const value = lookup(input.slice(start, end));
    pos = next;
    plain = false;
    hasContent = true;
    if (value === undefined) return; // an unset name adds nothing, not even an empty word
    if (quoted) {
      word += value;
      return;
    }
    for (const c of value) {
      // unquoted values are split into words
      if (isSpace(c)) {
        endWord();
      } else {
        startWord();
        word += c;
      }
    }
    plain = false;
  };

  while (pos < input.length) {
    const c = input[pos];
    if (c === "'") {
      startQuotedWord();
      const close = input.indexOf("'", pos + 1);
      const end = close < 0 ? input.length : close;
      word += input.slice(pos + 1, end);
      pos = end + 1;
    } else if (c === '"') {
      startQuotedWord();
      pos++;
      while (pos < input.length && input[pos] !== '"') {
        const d = input[pos];
        if (d === "\\" && pos + 1 < input.length && '"\\$`\n'.includes(input[pos + 1])) {
          word += input[pos + 1];
          pos += 2;
        } else if (d === "$") {
          expansion(true);
        } else {
          word += d;
          pos++;
        }
      }
      pos++;
    } else if (c === "\\") {
      startQuotedWord();
      if (pos + 1 < input.length) word += input[pos + 1];
      pos += 2;
    } else if (c === "$") {
      expansion(false);
    } else if (c === "|") {
      endWord();
      if (expectingTarget || !hasContent) throw new ShellSyntaxError("|");
      endCommand();
      pos++;
    } else if (c === "&") {
      endWord();
      // There's no && or mid-line &, so the only legal place is the very end.
      if (expectingTarget || !hasContent || input.slice(pos + 1).trim() !== "") {
        throw new ShellSyntaxError("&");
      }
      background = true;
      pos = input.length;
    } else if (c === ">") {
      let fd: 1 | 2 = 1;
      // The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
      // `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
      if (inWord && plain && (word === "1" || word === "2")) {
        fd = word === "1" ? 1 : 2;
        word = "";
        inWord = false;
      }
      endWord();
      if (expectingTarget) throw new ShellSyntaxError(">");
      const append = input[pos + 1] === ">";
      pos += append ? 2 : 1;
      expectingTarget = true;
      targetFd = fd;
      targetAppend = append;
      hasContent = true;
    } else if (c === "~") {
      const next = input[pos + 1];
      const standsAlone = next === undefined || next === "/" || isSpace(next);
      const home = lookup("HOME");
      if (!inWord && standsAlone && home !== undefined) {
        startQuotedWord();
        word += home;
      } else {
        startWord();
        word += "~";
      }
      pos++;
    } else {
      if (isSpace(c)) {
        endWord();
      } else {
        startWord();
        word += c;
      }
      pos++;
    }
  }

  endWord();
  if (expectingTarget) throw new ShellSyntaxError("newline");
  if (hasContent) {
    endCommand();
  } else if (commands.length > 0) {
    throw new ShellSyntaxError("newline"); // the line ended right after a |
  }
  return { commands, background };
}
