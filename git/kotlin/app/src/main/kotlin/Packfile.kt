import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.util.zip.DataFormatException
import java.util.zip.Inflater

/**
 * Unpacks a packfile into loose objects. A pack is "PACK", a version, an object
 * count, then the objects. Each one is either a whole object, or a delta: a
 * recipe for building it from another object in the pack.
 * See https://git-scm.com/docs/gitformat-pack
 */
class Packfile private constructor(private val pack: ByteArray) {
    private var position = 0

    /** A delta whose base is named by its hash (REF_DELTA) or by its offset in the pack (OFS_DELTA). */
    private class PendingDelta(val offset: Int, val baseHash: String?, val baseOffset: Int, val delta: ByteArray)

    private fun unpack(repository: Repository): Int {
        if (pack.size < 12 || String(pack, 0, 4, Charsets.US_ASCII) != "PACK") {
            throw GitException("server didn't send a packfile")
        }
        val count = ByteBuffer.wrap(pack, 8, 4).int
        position = 12

        val byOffset = HashMap<Int, GitObject>()
        val byHash = HashMap<String, GitObject>()
        var pending = mutableListOf<PendingDelta>()

        repeat(count) {
            val offset = position
            var b = nextByte()
            val type = (b shr 4) and 0x07
            // The size is a varint whose first 4 bits share a byte with the type.
            var size = (b and 0x0F).toLong()
            var shift = 4
            while ((b and 0x80) != 0) {
                b = nextByte()
                size = size or ((b and 0x7F).toLong() shl shift)
                shift += 7
            }

            when (type) {
                OFS_DELTA -> {
                    val baseOffset = offset - readOffsetDistance().toInt()
                    pending.add(PendingDelta(offset, null, baseOffset, inflate(size.toInt())))
                }
                REF_DELTA -> {
                    if (position + 20 > pack.size) throw GitException("pack ended in the middle of an object")
                    val baseHash = pack.copyOfRange(position, position + 20).toHex()
                    position += 20
                    pending.add(PendingDelta(offset, baseHash, -1, inflate(size.toInt())))
                }
                in TYPE_NAMES -> {
                    val obj = GitObject(TYPE_NAMES.getValue(type), inflate(size.toInt()))
                    byOffset[offset] = obj
                    byHash[repository.write(obj.type, obj.content)] = obj
                }
                else -> throw GitException("unknown object type $type in pack")
            }
        }

        // A delta's base may itself be a delta, so keep going until nothing more can be resolved.
        while (pending.isNotEmpty()) {
            val stillWaiting = mutableListOf<PendingDelta>()
            for (delta in pending) {
                val baseHash = delta.baseHash
                val base = if (baseHash != null) {
                    byHash[baseHash] ?: repository.readOrNull(baseHash)
                } else {
                    byOffset[delta.baseOffset]
                }
                if (base == null) {
                    stillWaiting.add(delta)
                    continue
                }
                val obj = GitObject(base.type, applyDelta(base.content, delta.delta))
                byOffset[delta.offset] = obj
                byHash[repository.write(obj.type, obj.content)] = obj
            }
            if (stillWaiting.size == pending.size) {
                throw GitException("${stillWaiting.size} delta(s) in the pack have no base object")
            }
            pending = stillWaiting
        }
        return count
    }

    private fun nextByte(): Int {
        if (position >= pack.size) throw GitException("pack ended in the middle of an object")
        return pack[position++].toInt() and 0xFF
    }

    /**
     * The OFS_DELTA distance has its own varint flavour: each continuation adds
     * one before shifting, so that no two encodings mean the same number.
     */
    private fun readOffsetDistance(): Long {
        var b = nextByte()
        var distance = (b and 0x7F).toLong()
        while ((b and 0x80) != 0) {
            b = nextByte()
            distance = ((distance + 1) shl 7) or (b and 0x7F).toLong()
        }
        return distance
    }

    /** Inflates the zlib stream at the current position, and moves past exactly the bytes it used. */
    private fun inflate(expectedSize: Int): ByteArray {
        val inflater = Inflater()
        inflater.setInput(pack, position, pack.size - position)
        val output = ByteArray(expectedSize)
        try {
            var filled = 0
            while (!inflater.finished()) {
                val produced = if (filled < output.size) {
                    inflater.inflate(output, filled, output.size - filled)
                } else {
                    // The data is all here, but zlib still has its end marker to read. Let it.
                    inflater.inflate(ByteArray(1)).also {
                        if (it > 0) throw GitException("object in pack is bigger than its header says")
                    }
                }
                filled += produced
                if (produced == 0 && !inflater.finished() && (inflater.needsInput() || inflater.needsDictionary())) {
                    throw GitException("pack ended in the middle of an object")
                }
            }
            if (filled != output.size) throw GitException("object in pack is smaller than its header says")
            position += inflater.bytesRead.toInt()
        } catch (e: DataFormatException) {
            throw GitException("corrupt object in pack", e)
        } finally {
            inflater.end()
        }
        return output
    }

    companion object {
        private val TYPE_NAMES = mapOf(1 to "commit", 2 to "tree", 3 to "blob", 4 to "tag")
        private const val OFS_DELTA = 6 // the base is given as a distance back in the pack
        private const val REF_DELTA = 7 // the base is given by its hash

        /** Writes every object in the pack to the repository. Returns how many there were. */
        fun unpackInto(pack: ByteArray, repository: Repository): Int = Packfile(pack).unpack(repository)

        /**
         * A delta starts with the base's size and the result's size, then a list of
         * instructions: copy a range out of the base, or insert new bytes taken from the delta itself.
         */
        fun applyDelta(base: ByteArray, delta: ByteArray): ByteArray {
            var i = 0
            fun byteAt(): Int {
                if (i >= delta.size) throw GitException("delta is truncated")
                return delta[i++].toInt() and 0xFF
            }

            // A plain little-endian varint, as used for the two sizes at the start of a delta.
            fun readSize(): Long {
                var value = 0L
                var shift = 0
                do {
                    val b = byteAt()
                    value = value or ((b and 0x7F).toLong() shl shift)
                    shift += 7
                } while ((b and 0x80) != 0)
                return value
            }

            val baseSize = readSize()
            val resultSize = readSize()
            if (baseSize != base.size.toLong()) {
                throw GitException("delta expects a base of $baseSize bytes, got ${base.size}")
            }

            val result = ByteArrayOutputStream(resultSize.toInt())
            while (i < delta.size) {
                val instruction = byteAt()
                when {
                    (instruction and 0x80) != 0 -> {
                        // Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
                        var offset = 0L
                        var size = 0
                        for (bit in 0 until 4) {
                            if ((instruction and (1 shl bit)) != 0) offset = offset or (byteAt().toLong() shl (8 * bit))
                        }
                        for (bit in 0 until 3) {
                            if ((instruction and (1 shl (4 + bit))) != 0) size = size or (byteAt() shl (8 * bit))
                        }
                        if (size == 0) size = 0x10000 // zero means 64 KiB, the one size that doesn't fit in the bits
                        if (offset + size > base.size) throw GitException("delta copies from outside its base")
                        result.write(base, offset.toInt(), size)
                    }
                    instruction != 0 -> {
                        // Insert the next `instruction` bytes of the delta as they are.
                        if (i + instruction > delta.size) throw GitException("delta insert runs past its end")
                        result.write(delta, i, instruction)
                        i += instruction
                    }
                    else -> throw GitException("delta contains a reserved zero instruction")
                }
            }
            if (result.size() != resultSize.toInt()) {
                throw GitException("delta produced ${result.size()} bytes, expected $resultSize")
            }
            return result.toByteArray()
        }
    }
}
