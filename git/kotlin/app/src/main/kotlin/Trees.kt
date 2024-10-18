import java.io.ByteArrayOutputStream
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.attribute.PosixFileAttributeView
import java.nio.file.attribute.PosixFilePermission
import java.util.Arrays
import kotlin.io.path.createDirectories
import kotlin.io.path.createSymbolicLinkPointingTo
import kotlin.io.path.isDirectory
import kotlin.io.path.isSymbolicLink
import kotlin.io.path.listDirectoryEntries
import kotlin.io.path.name
import kotlin.io.path.readBytes
import kotlin.io.path.readSymbolicLink
import kotlin.io.path.writeBytes

/** Tree objects: a directory listing of names, modes and the hashes of what they point to. */
object Trees {
    const val DIRECTORY = "40000"
    const val FILE = "100644"
    const val EXECUTABLE = "100755"
    const val SYMLINK = "120000"
    const val SUBMODULE = "160000"

    data class Entry(val mode: String, val name: String, val hash: String) {
        val isTree: Boolean get() = mode == DIRECTORY

        /** What ls-tree calls this entry. */
        val type: String
            get() = when (mode) {
                DIRECTORY -> "tree"
                SUBMODULE -> "commit"
                else -> "blob"
            }
    }

    /** Entries are "<mode> <name>\0<20 raw hash bytes>", back to back with no separators. */
    fun parse(content: ByteArray): List<Entry> = buildList {
        var position = 0
        while (position < content.size) {
            val space = content.indexOfByte(' '.code.toByte(), position)
            val nul = if (space < 0) -1 else content.indexOfByte(0, space)
            if (nul < 0 || nul + 21 > content.size) throw GitException("malformed tree object")
            val mode = content.decodeToString(position, space)
            val name = content.decodeToString(space + 1, nul)
            val hash = content.copyOfRange(nul + 1, nul + 21).toHex()
            add(Entry(mode, name, hash))
            position = nul + 21
        }
    }

    /**
     * Snapshots a directory as a tree, writing blobs and subtrees as it goes.
     * Returns null for a directory with nothing to store: Git can't record empty directories.
     */
    fun writeTree(repository: Repository, directory: Path): String? {
        val entries = directory.listDirectoryEntries().mapNotNull { child ->
            val name = child.name
            when {
                name == ".git" -> null
                child.isSymbolicLink() -> {
                    val target = child.readSymbolicLink().toString().toByteArray()
                    Entry(SYMLINK, name, repository.write("blob", target))
                }
                child.isDirectory(LinkOption.NOFOLLOW_LINKS) ->
                    writeTree(repository, child)?.let { Entry(DIRECTORY, name, it) }
                else -> {
                    val mode = if (isExecutable(child)) EXECUTABLE else FILE
                    Entry(mode, name, repository.write("blob", child.readBytes()))
                }
            }
        }
        return if (entries.isEmpty()) null else repository.write("tree", serialize(entries))
    }

    /**
     * Only trusts the execute bit where the file system really has one. On
     * Windows there is no such bit, and git ignores it there too.
     */
    private fun isExecutable(file: Path): Boolean {
        val posix = Files.getFileAttributeView(file, PosixFileAttributeView::class.java) ?: return false
        return PosixFilePermission.OWNER_EXECUTE in posix.readAttributes().permissions()
    }

    private fun serialize(entries: List<Entry>): ByteArray {
        // Git sorts by name, but compares a directory as if its name ended in "/".
        // So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
        val out = ByteArrayOutputStream()
        entries.sortedWith(Comparator { a, b -> Arrays.compareUnsigned(a.sortKey(), b.sortKey()) })
            .forEach { entry ->
                out.write("${entry.mode} ${entry.name}".toByteArray())
                out.write(0)
                out.write(entry.hash.hexToBytes())
            }
        return out.toByteArray()
    }

    private fun Entry.sortKey(): ByteArray = (if (isTree) "$name/" else name).toByteArray()

    /**
     * Recreates a tree's files under a directory, and records each one for the
     * index. Used by clone to check out the work tree.
     */
    fun checkout(
        repository: Repository,
        treeHash: String,
        directory: Path,
        prefix: String,
        checkedOut: MutableList<GitIndex.Entry>,
    ) {
        directory.createDirectories()
        for (entry in parse(repository.read(treeHash).content)) {
            val target = directory.resolve(entry.name)
            val path = prefix + entry.name
            when (entry.mode) {
                DIRECTORY -> checkout(repository, entry.hash, target, "$path/", checkedOut)
                SYMLINK -> {
                    val link = repository.read(entry.hash).content
                    target.createSymbolicLinkPointingTo(Path.of(link.decodeToString()))
                    checkedOut.add(GitIndex.Entry(path, entry.mode, entry.hash, link.size.toLong()))
                }
                SUBMODULE -> {
                    target.createDirectories() // a submodule: just leave an empty directory
                    checkedOut.add(GitIndex.Entry(path, entry.mode, entry.hash, 0))
                }
                else -> {
                    val content = repository.read(entry.hash).content
                    target.writeBytes(content)
                    if (entry.mode == EXECUTABLE) target.toFile().setExecutable(true)
                    checkedOut.add(GitIndex.Entry(path, entry.mode, entry.hash, content.size.toLong()))
                }
            }
        }
    }
}
