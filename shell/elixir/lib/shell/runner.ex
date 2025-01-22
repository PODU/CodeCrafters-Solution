defmodule Shell.Runner do
  @moduledoc """
  Starts the commands of a line and connects them.

  Erlang ports can't hand a child our terminal, and can't close a child's stdin while
  still reading its output, which pipelines need. So each program runs under
  `sh -c 'exec ...'`, with its arguments quoted for sh, and sh does the plumbing: named
  pipes (mkfifo) between programs, `>>` for redirections. Its argv[0] stays as typed.
  Builtins run right here in Elixir; what they write for the next command goes
  through a temporary file.

  The programs of one line belong to a process of their own, which passes on the last
  one's output, waits for it, gives the rest a moment and then stops them. A job is
  finished when that process is gone.
  """

  alias Shell.Builtins

  # How long the rest of a pipeline gets once its last command is done, in ms.
  @straggler_grace 200

  @doc """
  Runs a line. Returns {shell, nil} for a foreground line (once it's done) and
  {shell, {owner_pid, os_pid}} for a background one.
  """
  def run(shell, commands, background) do
    targets = Enum.map(commands, &open_redirections(shell, &1))

    programs =
      Enum.zip_with(commands, targets, fn command, target ->
        case {command.argv, target} do
          {[name | _], {:ok, _}} -> if Builtins.builtin?(name), do: nil, else: Builtins.locate(shell, name)
          _ -> nil
        end
      end)

    if length(commands) == 1 and not background and programs == [nil] do
      # A lone foreground builtin runs right here, so cd and exit work.
      [command] = commands
      [target] = targets
      {run_internally(shell, command, target, :terminal, false), nil}
    else
      run_pipeline(shell, commands, targets, programs, background)
    end
  end

  defp run_pipeline(shell, commands, targets, programs, background) do
    tmp = Path.join(System.tmp_dir!(), "shell-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    count = length(commands)
    stages = Enum.zip([commands, targets, programs]) |> Enum.with_index()
    program? = fn i -> i >= 0 and i < count and Enum.at(programs, i) != nil end
    stdout_of = fn i -> redirected_stdout(Enum.at(targets, i)) end

    # Builtins first. Their output for a following program waits for it in a file.
    for {{command, target, nil}, i} <- stages do
      sink =
        cond do
          i == count - 1 -> :terminal
          program?.(i + 1) -> {:file, Path.join(tmp, "in#{i + 1}")}
          true -> :discard
        end

      _ = run_internally(shell, command, target, sink, true)
      with {:file, path} <- sink, do: unless(File.exists?(path), do: File.write!(path, ""))
    end

    # Named pipes between neighbouring programs.
    for i <- 1..(count - 1)//1, program?.(i - 1), program?.(i), stdout_of.(i - 1) == nil do
      System.cmd("mkfifo", [Path.join(tmp, "p#{i}")])
    end

    interactive = Shell.Terminal.interactive?()

    scripts =
      for {{command, {:ok, target}, program}, i} <- stages, program != nil do
        stdin =
          cond do
            i == 0 and background -> "/dev/null"
            i == 0 and interactive -> Shell.Terminal.device()
            i == 0 -> "/dev/null"
            program?.(i - 1) and stdout_of.(i - 1) == nil -> Path.join(tmp, "p#{i}")
            program?.(i - 1) -> "/dev/null"
            true -> Path.join(tmp, "in#{i}")
          end

        stdout =
          cond do
            target.stdout != nil -> " >> " <> sh_quote(target.stdout)
            i == count - 1 -> ""
            program?.(i + 1) -> " > " <> sh_quote(Path.join(tmp, "p#{i + 1}"))
            # Builtins never read stdin; the program's output just goes nowhere.
            true -> " > /dev/null"
          end

        stderr = if target.stderr != nil, do: " 2>> " <> sh_quote(target.stderr), else: ""
        words = Enum.map_join(command.argv, " ", &sh_quote/1)
        # sh notes its pid (which exec keeps) for when the program is gone before we ask.
        pid_file = Path.join(tmp, "pid#{i}")
        {i == count - 1, pid_file,
         "echo $$ > #{sh_quote(pid_file)}; exec #{words} < #{sh_quote(stdin)}#{stdout}#{stderr}"}
      end

    parent = self()
    cwd = shell.cwd
    owner = spawn(fn -> own(parent, cwd, scripts, tmp) end)
    os_pid =
      receive do
        {:started, ^owner, pid} -> pid
      end

    if background do
      {shell, {owner, os_pid}}
    else
      ref = Process.monitor(owner)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      end

      {shell, nil}
    end
  end

  defp redirected_stdout({:ok, target}), do: target.stdout
  defp redirected_stdout(_), do: nil

  # Runs in the process that owns a line's programs.
  defp own(parent, cwd, scripts, tmp) do
    ports =
      for {last?, pid_file, script} <- scripts do
        port =
          Port.open({:spawn_executable, "/bin/sh"}, [
            :binary,
            :exit_status,
            :use_stdio,
            :hide,
            args: ["-c", script],
            arg0: "sh",
            cd: cwd
          ])

        {port, os_pid(port, pid_file), last?}
      end

    pid =
      case Enum.find(ports, fn {_, _, last?} -> last? end) || List.last(ports) do
        {_, os_pid, _} -> await_exec(os_pid)
        nil -> System.pid() |> String.to_integer()
      end

    send(parent, {:started, self(), pid})
    running = Map.new(ports, fn {port, os_pid, last?} -> {port, {os_pid, last?}} end)
    running = wait_for_last(running)
    running = grace(running, System.monotonic_time(:millisecond) + @straggler_grace)

    for {port, {os_pid, _}} <- running do
      # sh's own kill, as not every system has a kill program.
      System.cmd("/bin/sh", ["-c", "kill -TERM #{os_pid}"], stderr_to_stdout: true)
      catch_close(port)
    end

    File.rm_rf(tmp)
  end

  # sh execs the program straight away, but `[1] 1234` mustn't beat it: whoever looks
  # the pid up should find the program, not sh. Linux shows the switch in /proc.
  defp await_exec(os_pid, tries \\ 200) do
    case File.read("/proc/#{os_pid}/cmdline") do
      {:ok, "sh\0-c\0" <> _} when tries > 0 ->
        Process.sleep(1)
        await_exec(os_pid, tries - 1)

      _ ->
        os_pid
    end
  end

  # A quick program may have exited, and its port closed, before we ask for the pid.
  defp os_pid(port, pid_file) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> pid
      nil -> pid_file |> File.read!() |> String.trim() |> String.to_integer()
    end
  end

  defp wait_for_last(running) do
    if Enum.any?(running, fn {_, {_, last?}} -> last? end) do
      receive do
        {port, {:data, data}} when is_port(port) ->
          IO.binwrite(:stdio, data)
          wait_for_last(running)

        {port, {:exit_status, _}} when is_port(port) ->
          wait_for_last(Map.delete(running, port))
      end
    else
      running
    end
  end

  # `tail -f f | head -n 5` would hang if we waited for tail, which only notices that
  # head is gone on its next write. So the rest get a moment, then they're stopped.
  defp grace(running, _deadline) when map_size(running) == 0, do: running

  defp grace(running, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {port, {:exit_status, _}} when is_port(port) -> grace(Map.delete(running, port), deadline)
      {port, {:data, _}} when is_port(port) -> grace(running, deadline)
    after
      left -> running
    end
  end

  defp catch_close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  # Quotes a word for sh, so it reaches the program exactly as is.
  defp sh_quote(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  @doc false
  # Creates or truncates every target up front, like a shell does before running
  # anything. After that every writer appends, so `cmd > f 2> f` doesn't overwrite
  # itself. {:ok, %{stdout:, stderr:}}, or :error after complaining.
  def open_redirections(shell, command) do
    Enum.reduce_while(command.redirections, {:ok, %{stdout: nil, stderr: nil}}, fn r, {:ok, targets} ->
      path = Shell.resolve(shell, r.target)

      case File.write(path, "", if(r.append, do: [:append], else: [])) do
        :ok ->
          {:cont, {:ok, if(r.fd == 2, do: %{targets | stderr: path}, else: %{targets | stdout: path})}}

        {:error, reason} ->
          message =
            case reason do
              :eisdir -> "Is a directory"
              :eacces -> "Permission denied"
              _ -> "No such file or directory"
            end

          Shell.write_err("#{r.target}: #{message}\n")
          {:halt, :error}
      end
    end)
  end

  # Runs a builtin, or reports an unknown command, which obeys 2> just the same.
  # sink is :terminal, :discard or {:file, path}. Returns the new shell state.
  defp run_internally(shell, _command, :error, _sink, _subshell), do: shell
  defp run_internally(shell, %{argv: []}, _target, _sink, _subshell), do: shell

  defp run_internally(shell, %{argv: [name | _] = argv}, {:ok, target}, sink, in_subshell) do
    {shell, out, err} =
      cond do
        not Builtins.builtin?(name) -> {shell, "", "#{name}: command not found\n"}
        # In a pipeline each part is really a subshell, so cd and exit can't affect us.
        in_subshell and name in ["cd", "exit"] -> {shell, "", ""}
        # State changes from a subshell are thrown away.
        in_subshell -> shell |> Builtins.run(argv) |> put_elem(0, shell)
        true -> Builtins.run(shell, argv)
      end

    cond do
      target.stdout != nil -> File.write(target.stdout, out, [:append])
      match?({:file, _}, sink) -> File.write(elem(sink, 1), out, [:append])
      sink == :terminal -> Shell.write_out(out)
      true -> :ok
    end

    if target.stderr != nil, do: File.write(target.stderr, err, [:append]), else: Shell.write_err(err)
    shell
  end
end
