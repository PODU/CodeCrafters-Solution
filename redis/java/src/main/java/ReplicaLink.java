import java.io.BufferedOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.Socket;
import java.util.List;

/** The replica's side: connect to the master, do the handshake, then apply whatever it sends. */
final class ReplicaLink implements Runnable {
    private final String masterHost;
    private final int masterPort;
    private final int ourPort;
    private final Commands commands;

    ReplicaLink(String masterHost, int masterPort, int ourPort, Commands commands) {
        this.masterHost = masterHost;
        this.masterPort = masterPort;
        this.ourPort = ourPort;
        this.commands = commands;
    }

    @Override
    public void run() {
        try (Socket socket = new Socket(masterHost, masterPort)) {
            OutputStream out = new BufferedOutputStream(socket.getOutputStream());
            RespReader reader = new RespReader(socket.getInputStream());

            // Each step waits for the master's answer before moving on.
            send(out, "PING");
            reader.readLine();
            send(out, "REPLCONF", "listening-port", Integer.toString(ourPort));
            reader.readLine();
            send(out, "REPLCONF", "capa", "psync2");
            reader.readLine();
            send(out, "PSYNC", "?", "-1");
            reader.readLine(); // +FULLRESYNC <id> <offset>
            commands.loadSnapshot(reader.readSnapshot());

            followMaster(new Client(out, true), reader);
        } catch (IOException e) {
            System.out.println("Lost the connection to the master: " + e.getMessage());
        }
    }

    /**
     * From here on the master streams its writes. We apply them without replying,
     * except to GETACK, which asks how many bytes we've processed so far.
     */
    private void followMaster(Client master, RespReader reader) throws IOException {
        long processed = 0;
        while (true) {
            long before = reader.bytesRead();
            List<String> command = reader.readCommand();
            if (command == null) {
                return;
            }
            if (Replication.isGetAck(command)) {
                // The answer leaves out this GETACK itself, which is still being processed.
                master.send(Resp.bulkArray(List.of("REPLCONF", "ACK", Long.toString(processed))));
            } else if (!command.isEmpty()) {
                commands.executeFromMaster(master, command);
            }
            processed += reader.bytesRead() - before;
        }
    }

    private static void send(OutputStream out, String... command) throws IOException {
        out.write(Resp.bulkArray(List.of(command)));
        out.flush();
    }
}
