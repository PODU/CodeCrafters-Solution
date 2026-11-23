import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.file.Path
import kotlin.concurrent.thread

const val API_PRODUCE: Short = 0
const val API_FETCH: Short = 1
const val API_VERSIONS: Short = 18
const val API_DESCRIBE_TOPIC_PARTITIONS: Short = 75

/** Every request starts with this header (version 2), then the API's own body. */
class Request(val apiKey: Short, val apiVersion: Short, val correlationId: Int, val clientId: String?, val body: WireReader)

/**
 * Listens for clients and answers their requests. Each connection gets its own
 * thread, and requests on one connection are answered in order.
 */
class Broker(private val port: Int, private val logDirectory: Path) {
    fun run() {
        ServerSocket().use { listener ->
            listener.reuseAddress = true // the tester restarts us often, so don't trip over the old socket
            listener.bind(InetSocketAddress(port))
            while (true) {
                val socket = listener.accept()
                thread(isDaemon = true) { serve(socket) }
            }
        }
    }

    private fun serve(socket: Socket) {
        try {
            socket.use {
                val input = DataInputStream(BufferedInputStream(socket.getInputStream()))
                val output = DataOutputStream(BufferedOutputStream(socket.getOutputStream()))
                while (true) {
                    val message = ByteArray(input.readInt())
                    input.readFully(message)
                    val response = respond(parseHeader(message))
                    output.writeInt(response.size)
                    output.write(response)
                    output.flush()
                }
            }
        } catch (e: EOFException) {
            // The client hung up between requests, which is how connections normally end.
        } catch (e: Exception) {
            System.err.println("Dropping a connection: $e")
        }
    }

    private fun parseHeader(message: ByteArray): Request {
        val reader = WireReader(message)
        val apiKey = reader.int16()
        val apiVersion = reader.int16()
        val correlationId = reader.int32()
        val clientId = reader.nullableString()
        reader.skipTaggedFields()
        return Request(apiKey, apiVersion, correlationId, clientId, reader)
    }

    /** The response without its size prefix: the response header, then the body. */
    private fun respond(request: Request): ByteArray {
        val response = WireWriter().int32(request.correlationId)
        when (request.apiKey) {
            // ApiVersions always uses the old response header with no tagged fields, so
            // that even a client that doesn't know which versions we speak can read it.
            API_VERSIONS -> response.bytes(ApiVersions.respond(request))
            API_DESCRIBE_TOPIC_PARTITIONS -> response.emptyTaggedFields()
                .bytes(DescribeTopicPartitions.respond(request, ClusterMetadata.load(logDirectory)))
            API_FETCH -> response.emptyTaggedFields()
                .bytes(Fetch.respond(request, ClusterMetadata.load(logDirectory), logDirectory))
            API_PRODUCE -> response.emptyTaggedFields()
                .bytes(Produce.respond(request, ClusterMetadata.load(logDirectory), logDirectory))
            else -> throw IOException("unsupported API key ${request.apiKey}")
        }
        return response.toByteArray()
    }
}
