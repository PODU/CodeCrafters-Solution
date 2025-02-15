import os
import signal
import sys

from app.builtins import Builtins, ExitRequest
from app.completer import Completer
from app.editor import LineEditor
from app.history import History
from app.jobs import JobTable
from app.parser import ShellSyntaxError, parse
from app.runner import STDERR, STDOUT, Runner

PROMPT = "$ "


class Shell:
    """The read-eval-print loop, plus the state that builtins are allowed to change."""

    def __init__(self):
        self.history = History()
        self.jobs = JobTable()
        self.variables = {}
        self.completion_scripts = {}
        self.cwd = os.getcwd()
        self.builtins = Builtins(self)
        self.runner = Runner(self, self.builtins)
        self.editor = LineEditor(self.history, Completer(self))

    def run(self) -> int:
        history_file = os.environ.get("HISTFILE")
        if history_file is not None:
            self.history.load_at_startup(self.resolve(history_file))

        status = 0
        try:
            while True:
                self.jobs.report(STDOUT, include_running=False)
                line = self.editor.read_line(PROMPT)
                if line is None:
                    break
                if not line.strip():
                    continue
                self.history.add(line)
                self.execute(line)
        except ExitRequest as exit_request:
            status = exit_request.status

        if history_file is not None:
            self.history.save_at_exit(self.resolve(history_file))
        return status

    def execute(self, line: str):
        try:
            parsed = parse(line, self.variable)
        except ShellSyntaxError as e:
            STDERR.write(f"syntax error near unexpected token `{e.token}'\n")
            return
        if not parsed.commands:
            return
        pipeline = self.runner.start(parsed.commands, parsed.background)
        if parsed.background:
            command = line.strip()[:-1].strip()
            number = self.jobs.add(pipeline, command)
            STDOUT.write(f"[{number}] {pipeline.pid()}\n")
        else:
            pipeline.wait()

    def variable(self, name: str):
        """Shell variables win, then the environment. None if it's set in neither."""
        value = self.variables.get(name)
        return value if value is not None else os.environ.get(name)

    def resolve(self, path: str) -> str:
        return os.path.join(self.cwd, path)

    def change_directory(self, directory: str):
        self.cwd = directory
        os.chdir(directory)


def main():
    # Ctrl-C goes to the whole foreground process group. It should stop the running
    # command and leave the shell alone. A handler (unlike SIG_IGN) resets on exec.
    signal.signal(signal.SIGINT, lambda *_: None)
    sys.exit(Shell().run())


if __name__ == "__main__":
    main()
