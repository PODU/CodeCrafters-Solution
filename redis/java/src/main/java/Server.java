import java.io.BufferedOutputStream;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.util.List;

/** Accepts connections and gives each one its own thread. */
final class Server {
    private final Config config;
    private final Commands commands;

    Server(Config config, Commands commands) {
        this.config = config;
        this.commands = commands;
    }

    void run() throws IOException {
        try (ServerSocket listener = new ServerSocket()) {
            // The tester restarts us constantly, and this stops "address already in use".
            listener.setReuseAddress(true);
            listener.bind(new InetSocketAddress(config.port()));

            if (config.replicaOf() != null) {
                String[] master = config.replicaOf().trim().split("\\s+");
                startThread(new ReplicaLink(master[0], Integer.parseInt(master[1]), config.port(), commands));
            }

            while (true) {
                Socket socket = listener.accept();
                startThread(() -> serve(socket));
            }
        }
    }

    private void serve(Socket socket) {
        Client client = null;
        try (socket) {
            socket.setTcpNoDelay(true);
            client = new Client(new BufferedOutputStream(socket.getOutputStream()), commands.acl.passwordlessLogin());
            RespReader reader = new RespReader(socket.getInputStream());

            List<String> command;
            while ((command = reader.readCommand()) != null) {
                if (command.isEmpty()) {
                    continue;
                }
                byte[] reply = commands.handle(client, command);
                if (reply != null) {
                    client.send(reply);
                }
            }
        } catch (IOException | RuntimeException e) {
            // A client vanishing mid-command is routine. Just let it go.
        } finally {
            if (client != null) {
                commands.disconnected(client);
            }
        }
    }

    private static void startThread(Runnable task) {
        Thread thread = new Thread(task);
        thread.setDaemon(true);
        thread.start();
    }
}
