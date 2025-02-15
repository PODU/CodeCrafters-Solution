"""Starts programs and builtins and connects them with pipes."""

import os
import subprocess
import threading
import time

from app.builtins import NAMES, ExitRequest

STRAGGLER_GRACE = 0.2  # seconds the rest of a pipeline gets once its last command is done

# In a pipeline each part is really a subshell, so these can't affect the shell.
ONLY_MEANINGFUL_IN_THE_SHELL = {"cd", "exit"}


class FdWriter:
    """Unbuffered text output on a file descriptor."""

    def __init__(self, fd: int, owned: bool):
        self.fd = fd
        self.owned = owned

    def write(self, text: str):
        data = text.encode("utf-8")
        while data:
            try:
                written = os.write(self.fd, data)
            except BrokenPipeError:
                return  # whoever was reading has gone away
            data = data[written:]

    def close(self):
        if self.owned:
            os.close(self.fd)
            self.owned = False


STDOUT = FdWriter(1, owned=False)
STDERR = FdWriter(2, owned=False)


class Pipeline:
    """Everything started for one line. Its fate is decided by the last command."""

    def __init__(self, processes, last_process, last_thread):
        self.processes = processes
        self.last_process = last_process
        self.last_thread = last_thread

    def is_finished(self) -> bool:
        if self.last_process is not None:
            return self.last_process.poll() is not None
        return self.last_thread is None or not self.last_thread.is_alive()

    def wait(self):
        if self.last_process is not None:
            self.last_process.wait()
        elif self.last_thread is not None:
            self.last_thread.join()
        # `tail -f f | head -n 5` would hang if we waited for tail, which only notices
        # head is gone on its next write. So the rest get a moment, then they're stopped.
        deadline = time.monotonic() + STRAGGLER_GRACE
        for process in self.processes:
            try:
                process.wait(timeout=max(0.0, deadline - time.monotonic()))
            except subprocess.TimeoutExpired:
                pass
        self.stop_stragglers()

    def stop_stragglers(self):
        for process in self.processes:
            if process.poll() is None:
                process.terminate()
                process.wait()

    def pid(self) -> int:
        if self.last_process is not None:
            return self.last_process.pid
        return self.processes[-1].pid if self.processes else os.getpid()


class Runner:
    def __init__(self, shell, builtins):
        self.shell = shell
        self.builtins = builtins

    def start(self, commands, background: bool) -> Pipeline:
        count = len(commands)
        pipes = [os.pipe() for _ in range(count - 1)]
        processes = []
        last_process = None
        last_thread = None
        inline = count == 1 and not background

        for i, command in enumerate(commands):
            stdin_fd = pipes[i - 1][0] if i > 0 else None
            stdout_fd = pipes[i][1] if i < count - 1 else None
            targets = self.open_redirections(command)
            program = self.program_for(command) if targets is not None else None

            if program is not None:
                process = self.spawn(command, program, targets, stdin_fd, stdout_fd, background and i == 0)
                if process is not None:
                    processes.append(process)
                    if i == count - 1:
                        last_process = process
                for fd in (stdin_fd, stdout_fd):
                    if fd is not None:
                        os.close(fd)
                continue

            # Builtins never read stdin. Closing the reading end makes the writer get
            # SIGPIPE, which is how `ls | type exit` stays quiet.
            if stdin_fd is not None:
                os.close(stdin_fd)
            if inline:
                self.run_internally(command, targets, None, in_subshell=False)
            else:
                thread = threading.Thread(
                    target=self.run_internally, args=(command, targets, stdout_fd, True), daemon=True)
                thread.start()
                if i == count - 1:
                    last_thread = thread
                continue
            if stdout_fd is not None:
                os.close(stdout_fd)

        return Pipeline(processes, last_process, last_thread)

    def program_for(self, command):
        if not command.argv or command.argv[0] in NAMES:
            return None
        return self.builtins.locate(command.argv[0])

    def open_redirections(self, command):
        """Creates or truncates every target up front, like a shell does before running
        anything. After that every writer appends. Returns {fd: path}, or None after
        complaining if a target can't be opened."""
        targets = {}
        for redirection in command.redirections:
            path = self.shell.resolve(redirection.target)
            try:
                with open(path, "a" if redirection.append else "w"):
                    pass
            except OSError:
                STDERR.write(f"{redirection.target}: {_describe_open_failure(path)}\n")
                return None
            targets[redirection.fd] = path
        return targets

    def spawn(self, command, program, targets, stdin_fd, stdout_fd, background_first):
        files = []
        try:
            stdin = stdin_fd if stdin_fd is not None else (subprocess.DEVNULL if background_first else None)
            stdout = stdout_fd
            stderr = None
            if 1 in targets:
                stdout = open(targets[1], "ab")
                files.append(stdout)
            if 2 in targets:
                stderr = open(targets[2], "ab")
                files.append(stderr)
            # argv[0] stays as typed, so the program sees its own short name.
            return subprocess.Popen(command.argv, executable=program, cwd=self.shell.cwd,
                                    stdin=stdin, stdout=stdout, stderr=stderr)
        except OSError as e:
            STDERR.write(f"{command.argv[0]}: {e.strerror}\n")
            return None
        finally:
            for f in files:
                f.close()

    def run_internally(self, command, targets, sink_fd, in_subshell):
        """Runs a builtin, or reports an unknown command, which obeys 2> just the same."""
        out = err = None
        try:
            if targets is None or not command.argv:
                return
            name = command.argv[0]
            out = (FdWriter(os.open(targets[1], os.O_WRONLY | os.O_APPEND), owned=True) if 1 in targets
                   else FdWriter(sink_fd, owned=True) if sink_fd is not None
                   else STDOUT)
            sink_fd = None  # out owns it now
            err = FdWriter(os.open(targets[2], os.O_WRONLY | os.O_APPEND), owned=True) if 2 in targets else STDERR
            if name not in NAMES:
                err.write(f"{name}: command not found\n")
            elif not (in_subshell and name in ONLY_MEANINGFUL_IN_THE_SHELL):
                self.builtins.run(command.argv, out, err)
        except ExitRequest:
            raise
        except OSError as e:
            STDERR.write(f"{command.argv[0]}: {e.strerror}\n")
        finally:
            for writer in (out, err):
                if writer is not None:
                    writer.close()
            if sink_fd is not None:
                os.close(sink_fd)


def _describe_open_failure(path: str) -> str:
    if os.path.isdir(path):
        return "Is a directory"
    parent = os.path.dirname(os.path.abspath(path))
    return "Permission denied" if os.path.isdir(parent) else "No such file or directory"
