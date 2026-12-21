import { readdir, stat } from "node:fs/promises";
import { join, relative, sep } from "node:path";

import { parseFrontmatter } from "./frontmatter.ts";
import { isBlank, readUtf8, REGEX_NON_SPACE, REGEX_SPACE, strip } from "./text.ts";

// Skills live in .claude/skills/<name>/SKILL.md. https://agentskills.io/specification

// folder is relative to the working directory when possible (".claude/skills/apple").
export class Skill {
  constructor(
    readonly name: string,
    readonly description: string,
    readonly body: string,
    readonly folder: string,
    readonly forked: boolean,
    readonly modelInvocable: boolean,
  ) {}

  instructions(args: string): string {
    return (
      "Skill: " + this.name + " (located at " + this.folder + ")\n" +
      "Paths in the instructions below are relative to that folder.\n\n" +
      substitute(this.body, args)
    );
  }
}

export interface Expansion {
  skills: Skill[];
  arguments: string;
}

export class Skills {
  private readonly byName = new Map<string, Skill>();

  private constructor() {}

  static async discover(cwd: string): Promise<Skills> {
    const skills = new Skills();
    const root = join(cwd, ".claude", "skills");
    if (!(await isDirectory(root))) {
      return skills;
    }
    const folders: string[] = [];
    for (const entry of await readdir(root)) {
      if (await isFile(join(root, entry, "SKILL.md"))) {
        folders.push(entry);
      }
    }
    folders.sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));

    // The spec says the frontmatter name must match the folder; if not, the
    // folder wins since that's what /command refers to.
    for (const name of folders) {
      const folder = join(root, name);
      const parsed = parseFrontmatter(await readUtf8(join(folder, "SKILL.md")));
      const description = parsed.fields.get("description") ?? "";
      const forked = parsed.fields.get("context")?.toLowerCase() === "fork";
      const modelInvocable = parsed.fields.get("disable-model-invocation")?.toLowerCase() !== "true";
      const location = isInside(folder, cwd)
        ? relative(cwd, folder).replaceAll("\\", "/")
        : folder;
      skills.byName.set(name, new Skill(name, description, parsed.body, location, forked, modelInvocable));
    }
    return skills;
  }

  isEmpty(): boolean {
    return this.byName.size === 0;
  }

  find(name: string): Skill | null {
    return this.byName.get(name) ?? null;
  }

  // Names and descriptions only; bodies are loaded on demand.
  catalog(): string {
    let text = "You have access to the following skills:\n\n";
    for (const skill of this.byName.values()) {
      if (skill.modelInvocable) {
        text += "- " + skill.name + ": " + skill.description + "\n";
      }
    }
    text +=
      "\nIf a skill matches the user's request, call the Skill tool with its name\n" +
      "and follow the instructions it returns.";
    return text;
  }

  /**
   * "/apple /grape 4127": leading skill tokens are expanded and the rest is
   * shared argument text. A forked skill can't stack with others.
   */
  expand(prompt: string): Expansion {
    const expanded: Skill[] = [];
    let argsStart = prompt.length;
    for (const token of prompt.matchAll(new RegExp(`${REGEX_NON_SPACE}+`, "g"))) {
      const word = token[0];
      const skill = word.startsWith("/") ? (this.byName.get(word.substring(1)) ?? null) : null;
      const first = expanded[0];
      const stacks = first === undefined || (skill !== null && !skill.forked && !first.forked);
      if (skill === null || !stacks) {
        argsStart = token.index;
        break;
      }
      expanded.push(skill);
    }
    return {
      skills: expanded,
      arguments: expanded.length === 0 ? prompt : strip(prompt.substring(argsStart)),
    };
  }
}

const PLACEHOLDER = /\$ARGUMENTS\[(\d+)\]|\$ARGUMENTS|\$(\d+)/g;

/**
 * $ARGUMENTS is the whole argument text; $ARGUMENTS[n] / $n is the nth word
 * (0-based, "" if missing). Like Claude Code, a body with no placeholders gets
 * the arguments appended.
 */
export function substitute(body: string, args: string): string {
  const words = isBlank(args) ? [] : strip(args).split(new RegExp(`${REGEX_SPACE}+`));
  if (!new RegExp(PLACEHOLDER.source).test(body)) {
    return isBlank(args) ? body : body + "\n\nARGUMENTS: " + args;
  }
  return body.replace(PLACEHOLDER, (_match, bracketed: string | undefined, bare: string | undefined) => {
    const index = bracketed ?? bare;
    if (index === undefined) {
      return args;
    }
    const n = index.length > 6 ? Number.MAX_SAFE_INTEGER : Number.parseInt(index, 10);
    return n < words.length ? words[n]! : "";
  });
}

async function isDirectory(path: string): Promise<boolean> {
  try {
    return (await stat(path)).isDirectory();
  } catch {
    return false;
  }
}

async function isFile(path: string): Promise<boolean> {
  try {
    return (await stat(path)).isFile();
  } catch {
    return false;
  }
}

function isInside(path: string, directory: string): boolean {
  return path === directory || path.startsWith(directory.endsWith(sep) ? directory : directory + sep);
}
