# frozen_string_literal: true

require "uri"

# A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url>
class Magnet < Data.define(:info_hash, :name, :tracker_url)
  PREFIX = "magnet:?"
  HASH_PREFIX = "urn:btih:"

  def self.parse(link)
    raise ArgumentError, "not a magnet link: #{link}" unless link.start_with?(PREFIX)

    info_hash = nil
    name = nil
    tracker = nil
    link.delete_prefix(PREFIX).split("&").each do |parameter|
      key, separator, raw = parameter.partition("=")
      next if separator.empty?

      value = URI.decode_www_form_component(raw)
      case key
      when "xt"
        info_hash = parse_hex(value.delete_prefix(HASH_PREFIX)) if value.start_with?(HASH_PREFIX)
      when "dn" then name = value
      when "tr" then tracker ||= value # we only use the first tracker
      end
    end
    raise ArgumentError, "magnet link has no xt=urn:btih: info hash" if info_hash.nil?

    new(info_hash: info_hash, name: name, tracker_url: tracker)
  end

  def self.parse_hex(text)
    raise ArgumentError, "info hash isn't hex: #{text}" unless text.match?(/\A(?:\h\h)*\z/)

    [text].pack("H*")
  end
end
