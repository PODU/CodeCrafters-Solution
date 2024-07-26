import java.io.IOException;
import java.net.InetSocketAddress;

public class Main {
    private static final int PORT = 2053;

    /** ./your_program.sh [--resolver <ip>:<port>] */
    public static void main(String[] args) {
        Forwarder forwarder = null;
        for (int i = 0; i < args.length; i++) {
            if (args[i].equals("--resolver") && i + 1 < args.length) {
                forwarder = new Forwarder(parseAddress(args[++i]));
            } else {
                System.err.println("usage: ./your_program.sh [--resolver <ip>:<port>]");
                System.exit(1);
            }
        }

        try {
            new Server(forwarder).serve(PORT);
        } catch (IOException e) {
            System.err.println("Server stopped: " + e.getMessage());
            System.exit(1);
        }
    }

    /** "1.2.3.4:53". The port is split off at the last colon. */
    private static InetSocketAddress parseAddress(String address) {
        int colon = address.lastIndexOf(':');
        if (colon < 0) {
            return new InetSocketAddress(address, 53);
        }
        return new InetSocketAddress(address.substring(0, colon), Integer.parseInt(address.substring(colon + 1)));
    }
}
