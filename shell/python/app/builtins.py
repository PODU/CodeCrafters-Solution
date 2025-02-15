import os

from app.parser import is_valid_name

NAMES = {"cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type"}


class ExitRequest(Exception):
    def __init__(self, status: int):
        super().__init__(status)
        self.status = status


def find_executable(name: str):
    """Full path of the first executable called name in PATH, or None."""
    for directory in os.environ.get("PATH", "").split(os.pathsep):
        if directory:
            candidate = os.path.join(directory, name)
            if is_executable_file(candidate):
                return candidate
    return None


def executables_starting_with(prefix: str) -> set:
    names = set()
    for directory in os.environ.get("PATH", "").split(os.pathsep):
        try:
            entries = os.listdir(directory or ".")
        except OSError:
            continue  # PATH often lists directories that don't exist
        for entry in entries:
            if entry.startswith(prefix) and is_executable_file(os.path.join(directory, entry)):
                names.add(entry)
    return names


def is_executable_file(path: str) -> bool:
    return os.path.isfile(path) and os.access(path, os.X_OK)


class Builtins:
    def __init__(self, shell):
        self.shell = shell

    def locate(self, name: str):
        """Where running name would land: a PATH search, unless it contains a slash."""
        if "/" not in name:
            return find_executable(name)
        path = self.shell.resolve(name)
        return path if is_executable_file(path) else None

    def run(self, argv: list, out, err):
        name, args = argv[0], argv[1:]
        if name == "echo":
            out.write(" ".join(args) + "\n")
        elif name == "exit":
            raise ExitRequest(_exit_status(args))
        elif name == "pwd":
            out.write(self.shell.cwd + "\n")
        elif name == "cd":
            self.cd(args, err)
        elif name == "type":
            self.type(args, out, err)
        elif name == "history":
            self.history(args, out, err)
        elif name == "jobs":
            self.shell.jobs.report(out, include_running=True)
        elif name == "complete":
            self.complete(args, out, err)
        elif name == "declare":
            self.declare(args, out, err)

    def type(self, names, out, err):
        for name in names:
            location = None if name in NAMES else self.locate(name)
            if name in NAMES:
                out.write(f"{name} is a shell builtin\n")
            elif location is not None:
                out.write(f"{name} is {location}\n")
            else:
                err.write(f"{name}: not found\n")

    def cd(self, args, err):
        target = args[0] if args else self.shell.variable("HOME")
        if target is None:
            err.write("cd: HOME not set\n")
            return
        # normpath rather than realpath, so pwd shows the path the user went through.
        directory = os.path.normpath(self.shell.resolve(target))
        if os.path.isdir(directory):
            self.shell.change_directory(directory)
        elif os.path.exists(directory):
            err.write(f"cd: {target}: Not a directory\n")
        else:
            err.write(f"cd: {target}: No such file or directory\n")

    def history(self, args, out, err):
        history = self.shell.history
        if not args:
            out.write(history.format(len(history.entries)))
            return
        option = args[0]
        if option in ("-r", "-w", "-a"):
            path = args[1] if len(args) > 1 else os.environ.get("HISTFILE")
            if path is None:
                err.write(f"history: {option}: needs a file name\n")
                return
            try:
                resolved = self.shell.resolve(path)
                if option == "-r":
                    history.read_from(resolved)
                elif option == "-w":
                    history.write_to(resolved)
                else:
                    history.append_unsaved_to(resolved)
            except FileNotFoundError:
                err.write(f"history: {path}: No such file or directory\n")
            except OSError as e:
                err.write(f"history: {path}: {e.strerror}\n")
        elif option == "-c":
            history.clear()
        elif option.isdigit():
            out.write(history.format(int(option)))
        else:
            err.write(f"history: {option}: numeric argument required\n")

    def complete(self, args, out, err):
        scripts = self.shell.completion_scripts
        option = args[0] if args else "-p"
        names = args[1:]
        if option == "-C":
            if len(names) < 2:
                err.write("complete: usage: complete -C script name [name ...]\n")
                return
            for name in names[1:]:
                scripts[name] = names[0]
        elif option == "-r":
            if not names:
                scripts.clear()
            for name in names:
                scripts.pop(name, None)
        elif option == "-p":
            for name in names or sorted(scripts):
                if name in scripts:
                    out.write(f"complete -C '{scripts[name]}' {name}\n")
                else:
                    err.write(f"complete: {name}: no completion specification\n")
        else:
            err.write(f"complete: {option}: invalid option\n")

    def declare(self, args, out, err):
        variables = self.shell.variables
        if not args or args == ["-p"]:
            for name in sorted(variables):
                self.describe(name, out, err)
        elif args[0] == "-p":
            for name in args[1:]:
                self.describe(name, out, err)
        else:
            for assignment in args:
                name, equals, value = assignment.partition("=")
                if not is_valid_name(name):
                    err.write(f"declare: `{assignment}': not a valid identifier\n")
                elif equals:
                    variables[name] = value
                else:
                    variables.setdefault(name, None)  # declared, but with no value yet

    def describe(self, name, out, err):
        variables = self.shell.variables
        if name in variables:
            value = variables[name]
            out.write(f"declare -- {name}" + ("" if value is None else f'="{_escape(value)}"') + "\n")
        elif name in os.environ:
            out.write(f'declare -x {name}="{_escape(os.environ[name])}"\n')
        else:
            err.write(f"declare: {name}: not found\n")


def _escape(value: str) -> str:
    return "".join("\\" + c if c in '\\"$`' else c for c in value)


def _exit_status(args) -> int:
    if not args:
        return 0
    try:
        return int(args[0])
    except ValueError:
        return 2
