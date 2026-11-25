# frozen_string_literal: true

require "json"
require_relative "tools"

# The agent loop: send the conversation to the model, run whatever tools it
# asks for, send back their results, and repeat until it answers in plain text.
class Agent
  # A safety net against a model that never stops calling tools. Real tasks need far fewer.
  MAX_TURNS = 200
  # Forked skills can call skills too. This stops a skill that keeps forking itself.
  MAX_SUBAGENT_DEPTH = 3

  def initialize(chat, tools, skills, system_prompt)
    @chat = chat
    @tools = tools
    @skills = skills
    @system_prompt = system_prompt # nil when there's nothing to say beyond the tools
    @tool_specifications = []
    tools.add_specifications(@tool_specifications)
    return if skills.empty?

    skill = Tools.function(@tool_specifications, "Skill", "Load a skill's instructions into the conversation")
    Tools.string_property(skill, "name", "The name of the skill to use")
    Tools.string_property(skill, "args", "Optional arguments for the skill")
    Tools.required(skill, "name")
  end

  # A new conversation, starting with the system prompt if there is one.
  def new_conversation
    @system_prompt.nil? ? [] : [{ "role" => "system", "content" => @system_prompt }]
  end

  def self.add_user_message(messages, content)
    messages << { "role" => "user", "content" => content }
  end

  # Runs the loop over a conversation and returns the model's final answer.
  def run(messages, depth = 0)
    MAX_TURNS.times do
      reply = @chat.complete(messages, @tool_specifications)
      tool_calls = reply["tool_calls"]

      # Keep the assistant's turn exactly as needed for the next request: its
      # text, and its tool calls, which the tool results below refer back to.
      assistant = { "role" => "assistant", "content" => reply["content"] }
      messages << assistant
      return text_of(reply["content"]) unless tool_calls.is_a?(Array) && !tool_calls.empty?

      assistant["tool_calls"] = tool_calls

      tool_calls.each do |raw|
        call = raw.is_a?(Hash) ? raw : {}
        function = call["function"].is_a?(Hash) ? call["function"] : {}
        name = Tools.as_text(function["name"])
        arguments = Tools.as_text(function["arguments"])
        warn "[tool] #{name} #{arguments}"
        result = execute(name, arguments, depth)
        messages << { "role" => "tool", "tool_call_id" => Tools.as_text(call["id"]), "content" => result }
      end
    end
    raise IOError, "the model was still calling tools after #{MAX_TURNS} turns"
  end

  # A second run of the loop with a conversation of its own. It never sees the conversation that started it.
  def run_subagent(skill, arguments, depth)
    messages = new_conversation
    Agent.add_user_message(messages, skill.instructions(arguments))
    run(messages, depth)
  end

  private

  # Runs one tool call. Failures go back to the model as the tool's result,
  # so it can see what went wrong and try something else.
  def execute(name, raw_arguments, depth)
    arguments = raw_arguments.strip.empty? ? {} : JSON.parse(raw_arguments, quirks_mode: true)
    if name.casecmp?("Skill")
      args = arguments.is_a?(Hash) ? arguments["args"] : nil
      return invoke_skill(Tools.text(arguments, "name"), Tools.as_text(args), depth)
    end
    @tools.run(name, arguments) || "Error: unknown tool #{name}"
  rescue StandardError => e
    "Error: #{e.message}"
  end

  # The Skill tool. An ordinary skill's instructions come back as the result, and
  # the model follows them. A forked skill runs in a subagent instead: a fresh
  # conversation that starts from the skill's instructions alone. Only its answer
  # comes back.
  def invoke_skill(requested, arguments, depth)
    skill = @skills.find(requested.delete_prefix("/"))
    return "Error: no skill named #{requested}" if skill.nil? || !skill.model_invocable
    return skill.instructions(arguments) unless skill.forked
    return "Error: skills are nested too deeply to fork another subagent" if depth >= MAX_SUBAGENT_DEPTH

    "Skill #{skill.name} ran in a separate context and returned: #{run_subagent(skill, arguments, depth + 1)}"
  end

  # Message content is usually a string, but may be a list of parts.
  def text_of(content)
    return content.map { |part| Tools.as_text(part.is_a?(Hash) ? part["text"] : nil) }.join if content.is_a?(Array)

    Tools.as_text(content)
  end
end
