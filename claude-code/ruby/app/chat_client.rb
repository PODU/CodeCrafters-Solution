# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

# Talks to an OpenAI-compatible chat completions endpoint (OpenRouter by default).
# https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion
class ChatClient
  MODEL = "anthropic/claude-haiku-4.5"
  ATTEMPTS = 3

  def initialize(base_url, api_key)
    @endpoint = URI("#{base_url.sub(%r{/+\z}, '')}/chat/completions")
    @api_key = api_key
  end

  # Sends the conversation so far and returns the assistant's next message.
  def complete(messages, tools)
    body = { "model" => MODEL, "messages" => messages }
    body["tools"] = tools unless tools.empty?
    payload = JSON.generate(body)

    last_failure = nil
    (1..ATTEMPTS).each do |attempt|
      response = post(payload)
      status = response.code.to_i
      text = response.body.to_s.dup.force_encoding(Encoding::UTF_8)
      # Rate limits and server hiccups are worth another try. Anything else is our mistake.
      if status == 429 || status >= 500
        last_failure = "model request failed with HTTP #{status}: #{text}"
        sleep(attempt)
        next
      end
      raise IOError, "model request failed with HTTP #{status}: #{text}" unless status == 200

      reply = JSON.parse(text)
      # OpenRouter can report an error inside a 200 response.
      raise IOError, "model returned an error: #{JSON.generate(reply['error'])}" if reply.is_a?(Hash) && !reply["error"].nil?

      choices = reply.is_a?(Hash) ? reply["choices"] : nil
      raise IOError, "model response has no choices: #{text}" unless choices.is_a?(Array) && !choices.empty?

      message = choices[0].is_a?(Hash) ? choices[0]["message"] : nil
      return message.is_a?(Hash) ? message : {}
    end
    raise IOError, last_failure
  end

  private

  def post(payload)
    Net::HTTP.start(@endpoint.host, @endpoint.port, use_ssl: @endpoint.scheme == "https",
                                                    open_timeout: 20, read_timeout: 180, write_timeout: 180) do |http|
      request = Net::HTTP::Post.new(@endpoint)
      request["Authorization"] = "Bearer #{@api_key}"
      request["Content-Type"] = "application/json"
      request.body = payload
      http.request(request)
    end
  end
end
