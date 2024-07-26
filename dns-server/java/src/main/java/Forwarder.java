import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetSocketAddress;
import java.net.SocketTimeoutException;
import java.util.List;
import java.util.concurrent.ThreadLocalRandom;

/**
 * Passes questions on to another DNS server. That server only answers
 * messages with a single question in them, so each question goes on its own.
 */
final class Forwarder {
    // Clients usually give up after about two seconds, so leave time to answer them anyway.
    private static final int TIMEOUT_MILLIS = 1000;

    private final InetSocketAddress upstream;

    Forwarder(InetSocketAddress upstream) {
        this.upstream = upstream;
    }

    /** The upstream server's answers to one question, or null if it never replied. */
    List<Message.ResourceRecord> resolve(Message.Question question, boolean recursionDesired) throws IOException {
        // A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
        int id = ThreadLocalRandom.current().nextInt(0x10000);
        Message query = new Message(
                new Message.Header(id, false, 0, false, false, recursionDesired, false, 0),
                List.of(question), List.of(), List.of(), List.of());
        byte[] bytes = query.toBytes();

        // Each query gets its own socket, so replies can't get mixed up between threads.
        try (DatagramSocket socket = new DatagramSocket()) {
            socket.send(new DatagramPacket(bytes, bytes.length, upstream));
            byte[] buffer = new byte[4096];
            long deadline = System.currentTimeMillis() + TIMEOUT_MILLIS;
            while (System.currentTimeMillis() < deadline) {
                // Stray packets don't get to stretch the wait past the deadline.
                socket.setSoTimeout((int) Math.max(1, deadline - System.currentTimeMillis()));
                DatagramPacket packet = new DatagramPacket(buffer, buffer.length);
                try {
                    socket.receive(packet);
                } catch (SocketTimeoutException e) {
                    return null;
                }
                Message reply;
                try {
                    reply = Message.parse(packet.getData(), packet.getLength());
                } catch (IllegalArgumentException garbled) {
                    continue;
                }
                if (reply.header().response() && reply.header().id() == id) {
                    return reply.answers();
                }
            }
            return null;
        }
    }
}
