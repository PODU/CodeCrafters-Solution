import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.SocketAddress;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

/** Listens for DNS queries over UDP and answers each one on its own thread. */
final class Server {
    /** Handed out when there's no upstream server, or it had nothing for us. */
    private static final byte[] PLACEHOLDER_ADDRESS = {8, 8, 8, 8};
    private static final long PLACEHOLDER_TTL = 60;
    private static final int NOT_IMPLEMENTED = 4;
    private static final int FORMAT_ERROR = 1;

    private final Forwarder forwarder; // null means answer everything ourselves

    Server(Forwarder forwarder) {
        this.forwarder = forwarder;
    }

    void serve(int port) throws IOException {
        try (DatagramSocket socket = new DatagramSocket(port)) {
            System.out.println("Listening on UDP port " + port);
            while (true) {
                byte[] buffer = new byte[4096];
                DatagramPacket packet = new DatagramPacket(buffer, buffer.length);
                socket.receive(packet);
                byte[] request = Arrays.copyOf(packet.getData(), packet.getLength());
                SocketAddress client = packet.getSocketAddress();
                // Forwarding can take a while, so don't make other clients wait behind it.
                Thread.startVirtualThread(() -> respond(socket, request, client));
            }
        }
    }

    private void respond(DatagramSocket socket, byte[] request, SocketAddress client) {
        try {
            byte[] reply = answer(request);
            if (reply != null) {
                socket.send(new DatagramPacket(reply, reply.length, client));
            }
        } catch (IOException e) {
            System.err.println("Couldn't answer " + client + ": " + e.getMessage());
        }
    }

    /** Builds the reply to one request, or returns null when it's too broken to reply to. */
    byte[] answer(byte[] request) throws IOException {
        Message query;
        try {
            query = Message.parse(request, request.length);
        } catch (IllegalArgumentException e) {
            // We can still say "format error", as long as there's an ID to reply to.
            if (request.length < 2) {
                return null;
            }
            int id = ((request[0] & 0xFF) << 8) | (request[1] & 0xFF);
            return reply(id, 0, false, FORMAT_ERROR, List.of(), List.of());
        }

        Message.Header header = query.header();
        if (header.response()) {
            return null; // someone sent us a reply; answering it could start an endless back-and-forth
        }
        if (header.opcode() != 0) {
            // Only standard queries (opcode 0) are supported.
            return reply(header.id(), header.opcode(), header.recursionDesired(), NOT_IMPLEMENTED,
                    query.questions(), List.of());
        }

        // Ask about every question at once, so that several questions take no
        // longer than one. The answers still go out in question order.
        List<Future<List<Message.ResourceRecord>>> pending = new ArrayList<>();
        try (ExecutorService executor = Executors.newVirtualThreadPerTaskExecutor()) {
            for (Message.Question question : query.questions()) {
                pending.add(executor.submit(() -> answersFor(question, header.recursionDesired())));
            }
        }
        List<Message.ResourceRecord> answers = new ArrayList<>();
        for (Future<List<Message.ResourceRecord>> future : pending) {
            try {
                answers.addAll(future.get());
            } catch (InterruptedException | ExecutionException e) {
                throw new IOException("couldn't resolve a question", e);
            }
        }
        return reply(header.id(), 0, header.recursionDesired(), 0, query.questions(), answers);
    }

    private List<Message.ResourceRecord> answersFor(Message.Question question, boolean recursionDesired)
            throws IOException {
        if (forwarder != null) {
            List<Message.ResourceRecord> upstream = forwarder.resolve(question, recursionDesired);
            if (upstream != null && !upstream.isEmpty()) {
                return upstream;
            }
        }
        // Nobody to ask, or they didn't know: answer A questions with a fixed address.
        if (question.type() == Message.TYPE_A && question.questionClass() == Message.CLASS_IN) {
            return List.of(new Message.ResourceRecord(question.name(), Message.TYPE_A, Message.CLASS_IN,
                    PLACEHOLDER_TTL, PLACEHOLDER_ADDRESS));
        }
        return List.of();
    }

    private static byte[] reply(int id, int opcode, boolean recursionDesired, int responseCode,
                                List<Message.Question> questions, List<Message.ResourceRecord> answers) {
        Message.Header header = new Message.Header(id, true, opcode, false, false, recursionDesired, false, responseCode);
        return new Message(header, questions, answers, List.of(), List.of()).toBytes();
    }
}
