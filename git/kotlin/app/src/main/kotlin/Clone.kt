import java.io.ByteArrayOutputStream
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.nio.file.Path
import java.time.Duration
import kotlin.io.path.writeText

/**
 * git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
 *   1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
 *   2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back
 * Then unpack the objects, write the refs, and check out the files.
 */
class Clone(url: String) {
    private val url = url.trimEnd('/')

    private val http: HttpClient = HttpClient.newBuilder()
        .followRedirects(HttpClient.Redirect.NORMAL)
        .connectTimeout(Duration.ofSeconds(20))
        .build()

    /** The advertised refs, in the order the server listed them, and the branch HEAD points to. */
    private data class Advertisement(val refs: Map<String, String>, val defaultBranch: String)

    fun into(directory: Path) {
        val advertisement = discoverRefs()
        if (advertisement.refs.isEmpty()) throw GitException("the remote repository is empty")
        val branch = advertisement.defaultBranch
        val head = advertisement.refs["HEAD"] ?: throw GitException("the remote didn't say what HEAD is")

        val repository = Repository(directory)
        repository.init(branch)
        val pack = fetchPack(advertisement.refs.values.distinct())
        val count = Packfile.unpackInto(pack, repository)
        System.err.println("Unpacked $count objects")

        // Branches become remote-tracking refs, as in a normal clone. The default
        // branch also gets a local branch, since it's the one we check out.
        for ((name, hash) in advertisement.refs) {
            when {
                name.startsWith("refs/heads/") ->
                    repository.writeRef("refs/remotes/origin/" + name.removePrefix("refs/heads/"), hash)
                name.startsWith("refs/tags/") -> repository.writeRef(name, hash)
            }
        }
        repository.writeRef("refs/heads/$branch", head)
        repository.gitDirectory.resolve("config").writeText(
            "[core]\n\trepositoryformatversion = 0\n\tbare = false\n" +
                "[remote \"origin\"]\n\turl = $url\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n" +
                "[branch \"$branch\"]\n\tremote = origin\n" +
                "\tmerge = refs/heads/$branch\n",
        )

        val checkedOut = mutableListOf<GitIndex.Entry>()
        Trees.checkout(repository, Commits.treeOf(repository, head), repository.workTree, "", checkedOut)
        GitIndex.write(repository, checkedOut)
    }

    private fun discoverRefs(): Advertisement {
        val request = HttpRequest.newBuilder(URI.create("$url/info/refs?service=git-upload-pack"))
            .header("User-Agent", USER_AGENT)
            .timeout(Duration.ofSeconds(60))
            .GET()
            .build()
        val response = http.send(request, HttpResponse.BodyHandlers.ofByteArray())
        if (response.statusCode() != 200) throw GitException("couldn't list refs: HTTP ${response.statusCode()}")

        // The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
        // server's capabilities after a NUL, including which branch HEAD points to.
        val refs = linkedMapOf<String, String>()
        var defaultBranch = "main"
        val lines = PktLines(response.body())
        while (lines.hasMore) {
            // Flush packets (null) separate the service banner from the refs.
            var text = lines.next()?.decodeToString()?.trimEnd() ?: continue
            if (text.startsWith("#")) continue
            val nul = text.indexOf('\u0000')
            if (nul >= 0) {
                text.substring(nul + 1).split(' ')
                    .firstOrNull { it.startsWith(SYMREF_HEAD) }
                    ?.let { defaultBranch = it.removePrefix(SYMREF_HEAD) }
                text = text.substring(0, nul)
            }
            val parts = text.split(' ', limit = 2)
            if (parts.size == 2 && !parts[1].endsWith("^{}")) {
                refs[parts[1]] = parts[0]
            }
        }
        if ("HEAD" !in refs) {
            refs["refs/heads/$defaultBranch"]?.let { refs["HEAD"] = it }
        }
        return Advertisement(refs, defaultBranch)
    }

    /** Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is. */
    private fun fetchPack(wants: List<String>): ByteArray {
        val body = ByteArrayOutputStream()
        wants.forEachIndexed { index, want ->
            // ofs-delta lets the server use the smaller kind of delta. We can read both.
            body.writePktLine("want $want${if (index == 0) " ofs-delta" else ""}\n")
        }
        body.writePktFlush()
        body.writePktLine("done\n")

        val request = HttpRequest.newBuilder(URI.create("$url/git-upload-pack"))
            .header("User-Agent", USER_AGENT)
            .header("Content-Type", "application/x-git-upload-pack-request")
            .header("Accept", "application/x-git-upload-pack-result")
            .timeout(Duration.ofMinutes(5))
            .POST(HttpRequest.BodyPublishers.ofByteArray(body.toByteArray()))
            .build()
        val response = http.send(request, HttpResponse.BodyHandlers.ofByteArray())
        if (response.statusCode() != 200) throw GitException("couldn't fetch objects: HTTP ${response.statusCode()}")

        // The server says NAK (we have no objects in common), and the raw pack follows.
        val lines = PktLines(response.body())
        while (lines.hasMore) {
            val line = lines.next() ?: continue
            if (line.decodeToString().startsWith("NAK")) return lines.rest()
        }
        throw GitException("the server's answer has no packfile in it")
    }

    private companion object {
        const val USER_AGENT = "git/2.0 (codecrafters-kotlin)"
        const val SYMREF_HEAD = "symref=HEAD:refs/heads/"
    }
}
