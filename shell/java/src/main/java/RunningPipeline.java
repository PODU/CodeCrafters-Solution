import java.util.List;
import java.util.concurrent.TimeUnit;

/** Everything started for one command line. Its fate is decided by the last command. */
final class RunningPipeline {
    private static final long STRAGGLER_GRACE_MILLIS = 200;

    private final List<Process> processes;
    private final Process lastProcess;
    private final Thread lastWorker;

    /** At most one of lastProcess and lastWorker is set. Neither means it already ran inline. */
    RunningPipeline(List<Process> processes, Process lastProcess, Thread lastWorker) {
        this.processes = processes;
        this.lastProcess = lastProcess;
        this.lastWorker = lastWorker;
    }

    boolean isFinished() {
        if (lastProcess != null) {
            return !lastProcess.isAlive();
        }
        return lastWorker == null || !lastWorker.isAlive();
    }

    void waitUntilFinished() {
        try {
            if (lastProcess != null) {
                lastProcess.waitFor();
            } else if (lastWorker != null) {
                lastWorker.join();
            }

            // Bash waits for every command, but `tail -f file | head -n 5` could
            // then hang forever: tail only notices head is gone on its next write.
            // Once the last command is done, the rest get a moment to finish up.
            long deadline = System.currentTimeMillis() + STRAGGLER_GRACE_MILLIS;
            for (Process process : processes) {
                process.waitFor(Math.max(0, deadline - System.currentTimeMillis()), TimeUnit.MILLISECONDS);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        stopStragglers();
    }

    void stopStragglers() {
        processes.forEach(Process::destroy);
    }

    /** Job control reports the last program's pid. A builtin job has no process, so it gets ours. */
    long pid() {
        if (lastProcess != null) {
            return lastProcess.pid();
        }
        return processes.isEmpty() ? ProcessHandle.current().pid() : processes.get(processes.size() - 1).pid();
    }
}
