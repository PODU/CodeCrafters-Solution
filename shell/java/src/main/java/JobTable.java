import java.io.PrintStream;
import java.util.ArrayList;
import java.util.List;

final class JobTable {
    private record Job(int number, RunningPipeline pipeline, String command) { }

    private final List<Job> jobs = new ArrayList<>();

    /** One above the highest number in use, so numbers free up as jobs finish. */
    int add(RunningPipeline pipeline, String command) {
        int number = jobs.isEmpty() ? 1 : jobs.get(jobs.size() - 1).number + 1;
        jobs.add(new Job(number, pipeline, command));
        return number;
    }

    void listJobs(PrintStream out) {
        report(out, true);
    }

    /** Runs before each prompt, so finished jobs show up without anyone asking. */
    void reportFinishedJobs(PrintStream out) {
        report(out, false);
    }

    private void report(PrintStream out, boolean includeRunning) {
        List<Job> finished = new ArrayList<>();
        for (int i = 0; i < jobs.size(); i++) {
            Job job = jobs.get(i);
            char marker = marker(jobs.size() - 1 - i);
            if (job.pipeline.isFinished()) {
                out.println(formatLine(job.number, marker, "Done", job.command));
                finished.add(job);
            } else if (includeRunning) {
                out.println(formatLine(job.number, marker, "Running", job.command + " &"));
            }
        }

        for (Job job : finished) {
            job.pipeline.stopStragglers();
        }
        jobs.removeAll(finished);
    }

    private static char marker(int positionFromNewest) {
        return switch (positionFromNewest) {
            case 0 -> '+';
            case 1 -> '-';
            default -> ' ';
        };
    }

    private static String formatLine(int number, char marker, String status, String command) {
        return String.format("[%d]%c  %-24s%s", number, marker, status, command);
    }
}
