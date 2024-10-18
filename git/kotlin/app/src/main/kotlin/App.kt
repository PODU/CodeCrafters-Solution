import java.io.BufferedOutputStream
import java.io.FileDescriptor
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.Path
import kotlin.io.path.createDirectories
import kotlin.io.path.readBytes
import kotlin.system.exitProcess

/** Raw stdout: blob contents go out byte for byte, and lines end in "\n" on every platform. */
private val stdout = BufferedOutputStream(FileOutputStream(FileDescriptor.out))

private fun writeLine(text: String) = stdout.write("$text\n".toByteArray())

fun main(args: Array<String>) {
    if (args.isEmpty()) {
        System.err.println("usage: ./your_program.sh <command> [<args>]")
        exitProcess(1)
    }

    val repository = Repository(Path.of(""))
    try {
        val arguments = args.drop(1)
        when (args[0]) {
            "init" -> {
                repository.init("main")
                writeLine("Initialized git directory")
            }
            "cat-file" -> catFile(repository, arguments)
            "hash-object" -> hashObject(repository, arguments)
            "ls-tree" -> lsTree(repository, arguments)
            "write-tree" -> writeLine(
                Trees.writeTree(repository, repository.workTree) ?: repository.write("tree", ByteArray(0)),
            )
            "commit-tree" -> commitTree(repository, arguments)
            "clone" -> {
                val url = arguments.firstOrNull() ?: throw GitException("you must specify a repository to clone")
                val target = Path.of(arguments.getOrNull(1) ?: defaultDirectoryFor(url)).toAbsolutePath()
                target.createDirectories()
                Clone(url).into(target)
            }
            else -> {
                System.err.println("Unknown command: ${args[0]}")
                exitProcess(1)
            }
        }
    } catch (e: IOException) {
        stdout.flush()
        System.err.println("fatal: ${e.message}")
        exitProcess(128) // what git itself exits with on fatal errors
    } catch (e: InterruptedException) {
        stdout.flush()
        System.err.println("fatal: interrupted")
        exitProcess(128)
    }
    stdout.flush()
}

private fun catFile(repository: Repository, arguments: List<String>) {
    if (arguments.size < 2) throw GitException("usage: cat-file (-p | -t | -s) <object>")
    val (flag, hash) = arguments
    val obj = repository.read(hash)
    when (flag) {
        "-t" -> writeLine(obj.type)
        "-s" -> writeLine(obj.content.size.toString())
        "-p" -> if (obj.type == "tree") {
            printTree(obj, namesOnly = false)
        } else {
            // No newline of our own: blob contents come out exactly as stored.
            stdout.write(obj.content)
        }
        else -> throw GitException("unknown cat-file option $flag")
    }
}

private fun hashObject(repository: Repository, arguments: List<String>) {
    val file = arguments.lastOrNull() ?: throw GitException("usage: hash-object [-w] <file>")
    val content = Path.of(file).readBytes()
    writeLine(if ("-w" in arguments.dropLast(1)) repository.write("blob", content) else Repository.hash("blob", content))
}

private fun lsTree(repository: Repository, arguments: List<String>) {
    val hash = arguments.lastOrNull() ?: throw GitException("usage: ls-tree [--name-only] <tree>")
    val tree = repository.read(hash)
    if (tree.type != "tree") throw GitException("not a tree object")
    printTree(tree, namesOnly = "--name-only" in arguments.dropLast(1))
}

private fun printTree(tree: GitObject, namesOnly: Boolean) {
    for (entry in Trees.parse(tree.content)) {
        if (namesOnly) {
            writeLine(entry.name)
        } else {
            // The stored mode for a directory is 40000, but ls-tree pads it to six digits.
            writeLine("${entry.mode.padStart(6, '0')} ${entry.type} ${entry.hash}\t${entry.name}")
        }
    }
}

/** commit-tree <tree> [-p <parent>]... -m <message> */
private fun commitTree(repository: Repository, arguments: List<String>) {
    val tree = arguments.firstOrNull() ?: throw GitException("usage: commit-tree <tree> [-p <parent>]... -m <message>")
    val parents = mutableListOf<String>()
    val messages = mutableListOf<String>()
    val rest = arguments.drop(1).iterator()
    while (rest.hasNext()) {
        when (rest.next()) {
            "-p" -> parents.add(if (rest.hasNext()) rest.next() else throw GitException("-p needs a parent"))
            "-m" -> messages.add(if (rest.hasNext()) rest.next() else throw GitException("-m needs a message"))
        }
    }
    // Several -m flags become separate paragraphs, the way git does it.
    writeLine(Commits.commit(repository, tree, parents, messages.joinToString("\n\n")))
}

/** Like git: https://github.com/user/project.git clones into "project". */
private fun defaultDirectoryFor(url: String): String =
    url.trimEnd('/').substringAfterLast('/').removeSuffix(".git")
