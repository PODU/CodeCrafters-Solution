# frozen_string_literal: true

require "net/http"
require "uri"
require_relative "repository"
require_relative "trees"
require_relative "commits"
require_relative "pkt_lines"
require_relative "packfile"
require_relative "git_index"

# git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
#   1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
#   2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back
# Then unpack the objects, write the refs, and check out the files.
class GitClone
  USER_AGENT = "git/2.0 (codecrafters-ruby)"
  MAX_REDIRECTS = 5

  # Like git: https://github.com/user/project.git clones into "project".
  def self.default_directory_for(url)
    url.sub(%r{/+\z}, "").split("/").last.to_s.delete_suffix(".git")
  end

  def initialize(url)
    @url = url.sub(%r{/+\z}, "")
  end

  def into(directory)
    refs, default_branch = discover_refs
    head = refs["HEAD"] or raise GitError, "the remote repository is empty"

    FileUtils.mkdir_p(directory)
    repository = Repository.new(directory)
    repository.init(default_branch)
    pack = fetch_pack(refs.values.uniq)
    count = Packfile.unpack_into(pack, repository)
    warn "Unpacked #{count} objects"

    # Branches become remote-tracking refs, as in a normal clone. The default
    # branch also gets a local branch, since it's the one we check out.
    refs.each do |name, hash|
      if name.start_with?("refs/heads/")
        repository.write_ref("refs/remotes/origin/#{name.delete_prefix('refs/heads/')}", hash)
      elsif name.start_with?("refs/tags/")
        repository.write_ref(name, hash)
      end
    end
    repository.write_ref("refs/heads/#{default_branch}", head)
    File.binwrite(File.join(repository.git_dir, "config"), <<~CONFIG)
      [core]
      \trepositoryformatversion = 0
      \tbare = false
      [remote "origin"]
      \turl = #{@url}
      \tfetch = +refs/heads/*:refs/remotes/origin/*
      [branch "#{default_branch}"]
      \tremote = origin
      \tmerge = refs/heads/#{default_branch}
    CONFIG

    checked_out = []
    Trees.checkout(repository, Commits.tree_of(repository, head), directory, "", checked_out)
    GitIndex.write(repository, checked_out)
  end

  private

  # Returns the refs (name => hash, in the order the server sent them) and the default branch.
  def discover_refs
    body = request("#{@url}/info/refs?service=git-upload-pack")

    # The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
    # server's capabilities after a NUL, including which branch HEAD points to.
    refs = {}
    default_branch = "main"
    lines = PktLines.new(body)
    while lines.more?
      line = lines.next_line
      next if line.nil? # flush packets separate the service banner from the refs

      text = line.rstrip
      next if text.start_with?("#")

      text, capabilities = text.split("\0", 2)
      capabilities.to_s.split(" ").each do |capability|
        default_branch = capability.delete_prefix("symref=HEAD:refs/heads/") if capability.start_with?("symref=HEAD:refs/heads/")
      end
      hash, name = text.to_s.split(" ", 2)
      refs[name] = hash if name && !name.end_with?("^{}")
    end
    refs["HEAD"] ||= refs["refs/heads/#{default_branch}"] if refs.key?("refs/heads/#{default_branch}")
    [refs, default_branch]
  end

  # Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is.
  def fetch_pack(wants)
    # ofs-delta lets the server use the smaller kind of delta. We can read both.
    body = wants.each_with_index.map { |want, i| PktLines.line("want #{want}#{' ofs-delta' if i.zero?}\n") }.join
    body += PktLines::FLUSH + PktLines.line("done\n")
    response = request("#{@url}/git-upload-pack", body, {
                         "Content-Type" => "application/x-git-upload-pack-request",
                         "Accept" => "application/x-git-upload-pack-result"
                       })

    # The server says NAK (we have no objects in common), and the raw pack follows.
    lines = PktLines.new(response)
    while lines.more?
      line = lines.next_line
      return lines.rest if line&.start_with?("NAK")
    end
    raise GitError, "the server's answer has no packfile in it"
  end

  # GETs the URL, or POSTs body when there is one, following redirects. Returns the body as binary.
  def request(url, body = nil, headers = {})
    uri = URI(url)
    MAX_REDIRECTS.times do
      http_request = body ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
      http_request["User-Agent"] = USER_AGENT
      headers.each { |key, value| http_request[key] = value }
      http_request.body = body if body
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", read_timeout: 300) do |http|
        http.request(http_request)
      end
      case response
      when Net::HTTPRedirection then uri = URI.join(uri.to_s, response["location"])
      when Net::HTTPOK then return response.body.to_s.b
      else raise GitError, "HTTP #{response.code} from #{uri}"
      end
    end
    raise GitError, "too many redirects from #{url}"
  rescue SocketError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError => e
    raise GitError, "couldn't reach #{url}: #{e.message}"
  end
end
