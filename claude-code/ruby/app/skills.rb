# frozen_string_literal: true

require_relative "frontmatter"

# One skill. folder is how the skill's files are named in messages: relative
# to the working directory when possible, like ".claude/skills/apple".
Skill = Struct.new(:name, :description, :body, :folder, :forked, :model_invocable, keyword_init: true) do
  # The body as the model gets it: the skill's location first, so relative paths in it make sense.
  def instructions(arguments)
    "Skill: #{name} (located at #{folder})\n" \
      "Paths in the instructions below are relative to that folder.\n\n" +
      Skills.substitute(body, arguments)
  end
end

# Skills: folders under .claude/skills/, each holding a SKILL.md with YAML
# frontmatter (name, description, ...) and a body of instructions.
# https://agentskills.io/specification
class Skills
  # Java's \s, \S and \d are ASCII-only, as Ruby's are.
  TOKEN = /\S+/
  WHITESPACE = /\s+/
  PLACEHOLDER = /\$ARGUMENTS\[(\d+)\]|\$ARGUMENTS|\$(\d+)/

  def initialize
    @by_name = {}
  end

  # Finds the skills under <working_directory>/.claude/skills, sorted by folder name.
  def self.discover(working_directory)
    skills = new
    root = File.join(working_directory, ".claude", "skills")
    return skills unless File.directory?(root)

    folders = Dir.children(root).select { |name| File.file?(File.join(root, name, "SKILL.md")) }.sort
    folders.each do |name|
      folder = File.join(root, name)
      text = File.binread(File.join(folder, "SKILL.md")).force_encoding(Encoding::UTF_8).scrub
      fields, body = Frontmatter.parse(text)
      # The standard says name must match the folder. If they disagree, the folder wins,
      # since that's what a /command refers to.
      skills.add(Skill.new(
        name: name,
        description: fields.fetch("description", ""),
        body: body,
        folder: File.join(".claude", "skills", name),
        forked: fields.fetch("context", "").casecmp?("fork"),
        model_invocable: !fields.fetch("disable-model-invocation", "").casecmp?("true")
      ))
    end
    skills
  end

  def add(skill)
    @by_name[skill.name] = skill
  end

  def empty?
    @by_name.empty?
  end

  def find(name)
    @by_name[name]
  end

  # The catalog for the system prompt: names and descriptions only, never the bodies.
  def catalog
    text = +"You have access to the following skills:\n\n"
    @by_name.each_value do |skill|
      text << "- #{skill.name}: #{skill.description}\n" if skill.model_invocable
    end
    text << "\nIf a skill matches the user's request, call the Skill tool with its name\n"
    text << "and follow the instructions it returns."
  end

  # Expands "/apple /grape 4127". Every leading token naming a skill is expanded.
  # The first token that doesn't, and everything after it, is the argument text
  # for all of them. A forked skill runs on its own, so it only expands as the
  # first and only skill. Returns [skills, arguments].
  def expand(prompt)
    expanded = []
    arguments_start = prompt.length
    position = 0
    while (match = TOKEN.match(prompt, position))
      word = match[0]
      skill = word.start_with?("/") ? find(word[1..]) : nil
      stacks = expanded.empty? || (!skill.nil? && !skill.forked && !expanded[0].forked)
      if skill.nil? || !stacks
        arguments_start = match.begin(0)
        break
      end
      expanded << skill
      position = match.end(0)
    end
    [expanded, expanded.empty? ? prompt : prompt[arguments_start..].strip]
  end

  # Fills in $ARGUMENTS (the whole argument text), and $ARGUMENTS[n] or $n (one
  # whitespace-separated argument, counting from 0). Missing ones become "".
  # A body without placeholders still sees its arguments, appended at the end,
  # as Claude Code does.
  def self.substitute(body, arguments)
    blank = arguments.strip.empty?
    words = blank ? [] : arguments.strip.split(WHITESPACE)
    return blank ? body : "#{body}\n\nARGUMENTS: #{arguments}" unless PLACEHOLDER.match?(body)

    body.gsub(PLACEHOLDER) do
      index = Regexp.last_match(1) || Regexp.last_match(2)
      if index.nil?
        arguments
      else
        n = index.length > 6 ? words.length : index.to_i
        n < words.length ? words[n] : ""
      end
    end
  end
end
