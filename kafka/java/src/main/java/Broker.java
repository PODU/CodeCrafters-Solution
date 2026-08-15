import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.file.Path;

/**
 * Listens for clients and answers their requests. Each connection gets its own
 * thread, and requests on one connection are answered in order.
 */
final class Broker {
    static final short API_PRODUCE = 0;
    static final short API_FETCH = 1;
    static final short API_VERSIONS = 18;
    static final short API_DESCRIBE_TOPIC_PARTITIONS = 75;

    /** Every request starts with this header (version 2), then the API's own body. */
    record Request(short apiKey, short apiVersion, int correlationId, String clientId, WireReader body) { }

    private final int port;
    private final Path logDirectory;

    Broker(int port, Path logDirectory) {
        this.port = port;
        this.logDirectory = logDirectory;
    }

    void run() throws IOException {
        try (ServerSocket listener = new ServerSocket()) {
            listener.setReuseAddress(true); // the tester restarts us often, so don't trip over the old socket
            listener.bind(new InetSocketAddress(port));
            while (true) {
                Socket socket = listener.accept();
                Thread thread = new Thread(() -> serve(socket));
                thread.setDaemon(true);
                thread.start();
            }
        }
    }

    private void serve(Socket socket) {
        try (socket) {
            DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
            DataOutputStream out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream()));
            while (true) {
                int size = in.readInt();
                byte[] message = new byte[size];
                in.readFully(message);

                byte[] response = respond(parseHeader(message));
                out.writeInt(response.length);
                out.write(response);
                out.flush();
            }
        } catch (EOFException e) {
            // The client hung up between requests, which is how connections normally end.
        } catch (IOException | RuntimeException e) {
            System.err.println("Dropping a connection: " + e);
        }
    }

    private static Request parseHeader(byte[] message) {
        WireReader reader = new WireReader(message);
        short apiKey = reader.int16();
        short apiVersion = reader.int16();
        int correlationId = reader.int32();
        String clientId = reader.nullableString();
        reader.skipTaggedFields();
        return new Request(apiKey, apiVersion, correlationId, clientId, reader);
    }

    /** The response without its size prefix: the response header, then the body. */
    private byte[] respond(Request request) throws IOException {
        WireWriter response = new WireWriter().int32(request.correlationId());
        switch (request.apiKey()) {
            // ApiVersions always uses the old response header with no tagged fields, so
            // that even a client that doesn't know which versions we speak can read it.
            case API_VERSIONS -> response.bytes(ApiVersions.respond(request));
            case API_DESCRIBE_TOPIC_PARTITIONS -> response.emptyTaggedFields()
                    .bytes(DescribeTopicPartitions.respond(request, ClusterMetadata.load(logDirectory)));
            case API_FETCH -> response.emptyTaggedFields()
                    .bytes(Fetch.respond(request, ClusterMetadata.load(logDirectory), logDirectory));
            case API_PRODUCE -> response.emptyTaggedFields()
                    .bytes(Produce.respond(request, ClusterMetadata.load(logDirectory), logDirectory));
            default -> throw new IOException("unsupported API key " + request.apiKey());
        }
        return response.toByteArray();
    }
}
