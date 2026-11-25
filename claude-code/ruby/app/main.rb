# frozen_string_literal: true

require_relative "agent"
require_relative "chat_client"
require_relative "language_server"
require_relative "skills"
require_relative "tools"

LSP_GUIDANCE = "Use LSP for code navigation. Tool positions are one-based UTF-16.\n" \
               "Edit files with Write so the language server sees changes."

# A prompt starting with /name invokes skills directly. Their instructions
# replace the prompt, one user message per skill. A forked skill runs in a
# subagent, and its answer is the answer.
def answer(agent, skills, prompt)
  expanded, arguments = skills.expand(prompt.strip)
  if expanded.empty?
    messages = agent.new_conversation
    Agent.add_user_message(messages, prompt)
    return agent.run(messages)
  end
  return agent.run_subagent(expanded[0], arguments, 1) if expanded[0].forked

  messages = agent.new_conversation
  expanded.each { |skill| Agent.add_user_message(messages, skill.instructions(arguments)) }
  agent.run(messages)
end

# ./your_program.sh -p "<prompt>"
def main
  if ARGV.length < 2 || ARGV[0] != "-p"
    warn "Usage: program -p <prompt>"
    exit 1
  end
  prompt = ARGV[1].dup.force_encoding(Encoding::UTF_8)

  # CodeCrafters sets OPENROUTER_API_KEY and OPENROUTER_BASE_URL when it runs your tests.
  api_key = ENV.fetch("OPENROUTER_API_KEY", "")
  base_url = ENV.fetch("OPENROUTER_BASE_URL", "")
  base_url = "https://openrouter.ai/api/v1" if base_url.empty?
  if api_key.empty?
    warn "OPENROUTER_API_KEY is not set"
    exit 1
  end

  begin
    working_directory = Dir.pwd

    # Everything the model is told about up front has to be ready before the first request,
    # including the language server's configuration.
    language_server = LanguageServer.connect_if_available
    skills = Skills.discover(working_directory)

    system_parts = []
    system_parts << skills.catalog unless skills.empty?
    system_parts << LSP_GUIDANCE unless language_server.nil?
    system_prompt = system_parts.empty? ? nil : system_parts.join("\n\n")

    tools = Tools.new(working_directory, language_server)
    agent = Agent.new(ChatClient.new(base_url, api_key), tools, skills, system_prompt)
    $stdout.binmode
    $stdout.write(answer(agent, skills, prompt))
    $stdout.flush
  rescue StandardError => e
    $stdout.flush
    warn "Error: #{e.message}"
    exit 1
  end
end

main
