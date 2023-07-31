import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
 *   1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
 *   2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back
 * Then unpack the objects, write the refs, and check out the files.
 */
final class Clone {
    private static final String USER_AGENT = "git/2.0 (codecrafters-java)";

    private final HttpClient http = HttpClient.newBuilder()
            .followRedirects(HttpClient.Redirect.NORMAL)
            .connectTimeout(Duration.ofSeconds(20))
            .build();

    private final String url;

    Clone(String url) {
        this.url = url.endsWith("/") ? url.substring(0, url.length() - 1) : url;
    }

    void into(Path directory) throws IOException, InterruptedException {
        Advertisement adv = discoverRefs();
        if (adv.refs().isEmpty()) {
            throw new IOException("the remote repository is empty");
        }

        Repository repository = new Repository(directory);
        repository.init(adv.defaultBranch());
        byte[] pack = fetchPack(new LinkedHashSet<>(adv.refs().values()));
        int count = Packfile.unpackInto(pack, repository);
        System.err.println("Unpacked " + count + " objects");

        // Branches become remote-tracking refs, as in a normal clone. The default
        // branch also gets a local branch, since it's the one we check out.
        for (Map.Entry<String, String> ref : adv.refs().entrySet()) {
            String name = ref.getKey();
            if (name.startsWith("refs/heads/")) {
                repository.writeRef("refs/remotes/origin/" + name.substring("refs/heads/".length()), ref.getValue());
            } else if (name.startsWith("refs/tags/")) {
                repository.writeRef(name, ref.getValue());
            }
        }
        String head = adv.refs().get("HEAD");
        repository.writeRef("refs/heads/" + adv.defaultBranch(), head);
        Files.writeString(repository.gitDirectory.resolve("config"),
                "[core]\n\trepositoryformatversion = 0\n\tbare = false\n"
                        + "[remote \"origin\"]\n\turl = " + url + "\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
                        + "[branch \"" + adv.defaultBranch() + "\"]\n\tremote = origin\n"
                        + "\tmerge = refs/heads/" + adv.defaultBranch() + "\n");

        List<Index.Entry> checkedOut = new ArrayList<>();
        Trees.checkout(repository, Commits.treeOf(repository, head), directory, "", checkedOut);
        Index.write(repository, checkedOut);
    }

    private record Advertisement(Map<String, String> refs, String defaultBranch) { }

    private Advertisement discoverRefs() throws IOException, InterruptedException {
        HttpResponse<byte[]> response = http.send(HttpRequest.newBuilder(URI.create(url + "/info/refs?service=git-upload-pack"))
                .header("User-Agent", USER_AGENT)
                .timeout(Duration.ofSeconds(60))
                .GET().build(), HttpResponse.BodyHandlers.ofByteArray());
        if (response.statusCode() != 200) {
            throw new IOException("couldn't list refs: HTTP " + response.statusCode());
        }

        // The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
        // server's capabilities after a NUL, including which branch HEAD points to.
        Map<String, String> refs = new LinkedHashMap<>();
        String defaultBranch = "main";
        PktLines lines = new PktLines(response.body());
        while (lines.hasMore()) {
            byte[] line = lines.next();
            if (line == null) {
                continue; // flush packets separate the service banner from the refs
            }
            String text = new String(line, StandardCharsets.UTF_8).stripTrailing();
            if (text.startsWith("#")) {
                continue;
            }
            int nul = text.indexOf('\0');
            if (nul >= 0) {
                for (String capability : text.substring(nul + 1).split(" ")) {
                    if (capability.startsWith("symref=HEAD:refs/heads/")) {
                        defaultBranch = capability.substring("symref=HEAD:refs/heads/".length());
                    }
                }
                text = text.substring(0, nul);
            }
            String[] parts = text.split(" ", 2);
            if (parts.length == 2 && !parts[1].endsWith("^{}")) {
                refs.put(parts[1], parts[0]);
            }
        }
        if (!refs.containsKey("HEAD") && refs.containsKey("refs/heads/" + defaultBranch)) {
            refs.put("HEAD", refs.get("refs/heads/" + defaultBranch));
        }
        return new Advertisement(refs, defaultBranch);
    }

    /** Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is. */
    private byte[] fetchPack(Set<String> wants) throws IOException, InterruptedException {
        ByteArrayOutputStream request = new ByteArrayOutputStream();
        boolean first = true;
        for (String want : wants) {
            // ofs-delta lets the server use the smaller kind of delta. We can read both.
            PktLines.write(request, "want " + want + (first ? " ofs-delta" : "") + "\n");
            first = false;
        }
        PktLines.writeFlush(request);
        PktLines.write(request, "done\n");

        HttpResponse<byte[]> response = http.send(HttpRequest.newBuilder(URI.create(url + "/git-upload-pack"))
                .header("User-Agent", USER_AGENT)
                .header("Content-Type", "application/x-git-upload-pack-request")
                .header("Accept", "application/x-git-upload-pack-result")
                .timeout(Duration.ofMinutes(5))
                .POST(HttpRequest.BodyPublishers.ofByteArray(request.toByteArray()))
                .build(), HttpResponse.BodyHandlers.ofByteArray());
        if (response.statusCode() != 200) {
            throw new IOException("couldn't fetch objects: HTTP " + response.statusCode());
        }

        // The server says NAK (we have no objects in common), and the raw pack follows.
        PktLines lines = new PktLines(response.body());
        while (lines.hasMore()) {
            byte[] line = lines.next();
            if (line != null && new String(line, StandardCharsets.US_ASCII).startsWith("NAK")) {
                return lines.rest();
            }
        }
        throw new IOException("the server's answer has no packfile in it");
    }
}
