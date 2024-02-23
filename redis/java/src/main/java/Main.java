import java.io.IOException;

public class Main {
    public static void main(String[] args) throws IOException {
        Config config = Config.fromArgs(args);
        Commands commands = new Commands(new Database(), config);
        commands.restorePersistedData();
        new Server(config, commands).run();
    }
}
