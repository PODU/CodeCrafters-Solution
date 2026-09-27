import fs from "node:fs";
import path from "node:path";

import { parseFrontmatter } from "./frontmatter.js";
import { equalsIgnoreCase, isBlank, JAVA_NON_SPACE, JAVA_SPACE, readUtf8, strip } from "./strings.js";

/**
 * One skill. folder is how the skill's files are named in messages: relative
 * to the working directory when possible, like ".claude/skills/apple".
 */
export class Skill {
  constructor(name, description, body, folder, forked, modelInvocable) {
    this.name = name;
    this.description = description;
    this.body = body;
    this.folder = folder;
    this.forked = forked;
    this.modelInvocable = modelInvocable;
  }

  /** The body as the model gets it: the skill's location first, so relative paths in it make sense. */
  instructions(args) {
    return (
      "Skill: " + this.name + " (located at " + this.folder + ")\n" +
      "Paths in the instructions below are relative to that folder.\n\n" +
      substitute(this.body, args)
    );
  }
}

/**
 * Skills: folders under .claude/skills/, each holding a SKILL.md with YAML
 * frontmatter (name, description, ...) and a body of instructions.
 * https://agentskills.io/specification
 */
export class Skills {
  constructor() {
    /** @type {Map<string, Skill>} */
    this.byName = new Map();
  }

  /** Finds the skills under <workingDirectory>/.claude/skills, sorted by folder name. */
  static discover(workingDirectory) {
    const skills = new Skills();
    const root = path.join(workingDirectory, ".claude", "skills");
    if (!isDirectory(root)) {
      return skills;
    }
    const folders = fs
      .readdirSync(root)
      .map((entry) => path.join(root, entry))
      .filter((folder) => isFile(path.join(folder, "SKILL.md")))
      .sort();
    for (const folder of folders) {
      const parsed = parseFrontmatter(readUtf8(path.join(folder, "SKILL.md")));
      // The standard says name must match the folder. If they disagree, the folder wins,
      // since that's what a /command refers to.
      const name = path.basename(folder);
      const description = parsed.fields.get("description") ?? "";
      const forked = equalsIgnoreCase("fork", parsed.fields.get("context"));
      const modelInvocable = !equalsIgnoreCase("true", parsed.fields.get("disable-model-invocation"));
      const relative = path.relative(workingDirectory, folder);
      const location =
        relative !== "" && !relative.startsWith("..") && !path.isAbsolute(relative)
          ? relative.replaceAll("\\", "/")
          : folder;
      skills.byName.set(name, new Skill(name, description, parsed.body, location, forked, modelInvocable));
    }
    return skills;
  }

  isEmpty() {
    return this.byName.size === 0;
  }

  find(name) {
    return this.byName.get(name) ?? null;
  }

  /** The catalog for the system prompt: names and descriptions only, never the bodies. */
  catalog() {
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
   * Expands "/apple /grape 4127". Every leading token naming a skill is expanded.
   * The first token that doesn't, and everything after it, is the argument text
   * for all of them. A forked skill runs on its own, so it only expands as the
   * first and only skill.
   *
   * Returns { skills: Skill[], arguments: string }.
   */
  expand(prompt) {
    const expanded = [];
    const token = new RegExp(JAVA_NON_SPACE + "+", "g");
    let argumentsStart = prompt.length;
    let match;
    while ((match = token.exec(prompt)) !== null) {
      const word = match[0];
      const skill = word.startsWith("/") ? this.find(word.substring(1)) : null;
      const stacksWithPrevious =
        expanded.length === 0 || (skill !== null && !skill.forked && !expanded[0].forked);
      if (skill === null || !stacksWithPrevious) {
        argumentsStart = match.index;
        break;
      }
      expanded.push(skill);
    }
    return {
      skills: expanded,
      arguments: expanded.length === 0 ? prompt : strip(prompt.substring(argumentsStart)),
    };
  }
}

const PLACEHOLDER = /\$ARGUMENTS\[(\d+)]|\$ARGUMENTS|\$(\d+)/g;

/**
 * Fills in $ARGUMENTS (the whole argument text), and $ARGUMENTS[n] or $n (one
 * whitespace-separated argument, counting from 0). Missing ones become "".
 * A body without placeholders still sees its arguments, appended at the end,
 * as Claude Code does.
 */
export function substitute(body, args) {
  const words = isBlank(args) ? [] : strip(args).split(new RegExp(JAVA_SPACE + "+"));
  if (!new RegExp(PLACEHOLDER.source).test(body)) {
    return isBlank(args) ? body : body + "\n\nARGUMENTS: " + args;
  }
  return body.replace(PLACEHOLDER, (_match, bracketed, dollar) => {
    const index = bracketed ?? dollar;
    if (index === undefined) {
      return args;
    }
    const n = index.length > 6 ? Number.MAX_SAFE_INTEGER : parseInt(index, 10);
    return n < words.length ? words[n] : "";
  });
}

function isDirectory(file) {
  try {
    return fs.statSync(file).isDirectory();
  } catch {
    return false;
  }
}

function isFile(file) {
  try {
    return fs.statSync(file).isFile();
  } catch {
    return false;
  }
}
