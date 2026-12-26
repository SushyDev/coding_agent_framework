defmodule CodingAgentFramework.SideBySide do
  @moduledoc """
  Runs an umbrella's apps' tests side by side (F-916): one compile, then each app's tests in a VM
  of its own, at most `apps` at a time, the longest first. `mix caf.test` and the root's `test`
  alias call it; it uses nothing but Elixir's own library, so a bare `elixir -pa` VM may run it.

  **Each app's VM** starts from the root as `mix do --app <app> test --no-compile
  --no-deps-check`, so it reads the root compile's consolidated protocols, which an app run alone
  does not. It goes through a `sh` with job control (`set -m`), so it leads a process group of its
  own. `priv/side_by_side_watch.exs`, which every VM loads first, ends the VM, its cleanup run, at
  TERM and at the end of its stdin, a pipe only this command holds. So a KILL of the command ends
  every VM too.

  **The output** is each app's whole output when it ends, then one line of the command's own that
  names each app that is not green. Each minute in which some VM wrote output there is also one
  progress line. Neither line holds a word a reader of `Result:` and `Failed:` lines counts.
  """

  @type opts :: %{
          required(:apps) => pos_integer,
          required(:timeout_ms) => pos_integer,
          optional(:force) => boolean,
          optional(:warnings_as_errors) => boolean,
          optional(:formatters) => [String.t()],
          optional(:formatter_file) => String.t() | nil,
          optional(:times) => %{String.t() => number},
          optional(:only) => [String.t()],
          optional(:tick_ms) => pos_integer,
          optional(:stop_ms) => pos_integer,
          optional(:out) => (iodata -> any)
        }

  @doc """
  The options from `args` (the words after `mix test`) and the environment `env`, or
  `{:refused, reason}` naming what is wrong. `CAF_TEST_APPS` and `CAF_TEST_TIMEOUT` (seconds) are
  required, each a positive whole number. `CAF_TEST_FORMATTER_FILE`, if set, is an absolute path
  that is there, and `CAF_TEST_TIMES`, if set, a file of `app seconds` lines.

      iex> alias CodingAgentFramework.SideBySide
      iex> env = %{"CAF_TEST_APPS" => "4", "CAF_TEST_TIMEOUT" => "3000"}
      iex> {:ok, opts} = SideBySide.options(["--force", "--warnings-as-errors"], env)
      iex> {opts.apps, opts.timeout_ms, opts.force, opts.warnings_as_errors}
      {4, 3_000_000, true, true}
      iex> SideBySide.options([], Map.delete(env, "CAF_TEST_TIMEOUT"))
      {:refused, {:not_a_positive_whole_number, "CAF_TEST_TIMEOUT", nil}}
      iex> SideBySide.options(["--seed", "0"], env)
      {:refused, {:unknown_words, ["--seed", "0"]}}
  """
  @spec options([String.t()], %{String.t() => String.t()}) :: {:ok, opts} | {:refused, term}
  def options(args, env) do
    {parsed, rest, invalid} =
      OptionParser.parse(args,
        strict: [force: :boolean, warnings_as_errors: :boolean, formatter: :keep]
      )

    # The words it does not take, in the order given.
    bad = MapSet.new(rest ++ Enum.flat_map(invalid, fn {k, v} -> [k | List.wrap(v)] end))
    unknown = Enum.filter(args, &MapSet.member?(bad, &1))

    with [] <- unknown,
         {:ok, apps} <- positive(env, "CAF_TEST_APPS"),
         {:ok, seconds} <- positive(env, "CAF_TEST_TIMEOUT"),
         {:ok, file} <- formatter_file(env["CAF_TEST_FORMATTER_FILE"]),
         {:ok, times} <- times(env["CAF_TEST_TIMES"]) do
      {:ok,
       %{
         apps: apps,
         timeout_ms: seconds * 1_000,
         force: Keyword.get(parsed, :force, false),
         warnings_as_errors: Keyword.get(parsed, :warnings_as_errors, false),
         formatters: Keyword.get_values(parsed, :formatter),
         formatter_file: file,
         times: times
       }}
    else
      [_ | _] = words -> {:refused, {:unknown_words, words}}
      refused -> refused
    end
  end

  defp positive(env, name) do
    case Integer.parse(env[name] || "") do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:refused, {:not_a_positive_whole_number, name, env[name]}}
    end
  end

  defp formatter_file(nil), do: {:ok, nil}

  defp formatter_file(path) do
    cond do
      Path.type(path) != :absolute -> {:refused, {:formatter_file_not_absolute, path}}
      not File.regular?(path) -> {:refused, {:formatter_file_not_there, path}}
      true -> {:ok, path}
    end
  end

  defp times(nil), do: {:ok, %{}}

  defp times(path) do
    case File.read(path) do
      {:ok, text} ->
        times =
          for line <- String.split(text, "\n", trim: true),
              [app, s] <- [String.split(line)],
              {n, _} <- [Float.parse(s)],
              into: %{},
              do: {app, n}

        {:ok, times}

      {:error, reason} ->
        {:refused, {:times_file, path, reason}}
    end
  end

  @doc """
  `apps` in the order they start: the longest by `times` first, then those with no time, in
  their own order.

      iex> CodingAgentFramework.SideBySide.order(["a", "b", "c", "d"], %{"b" => 5, "c" => 9})
      ["c", "b", "a", "d"]
  """
  @spec order([String.t()], %{String.t() => number}) :: [String.t()]
  def order(apps, times) do
    {known, unknown} = Enum.split_with(apps, &Map.has_key?(times, &1))
    Enum.sort_by(known, &times[&1], :desc) ++ unknown
  end

  @doc """
  How an app's VM ended, from its `exit` status and its `output`: `:green`, `{:red, exit}`,
  `{:warnings, exit}` (its test files warned and nothing failed), `{:no_result, exit}` (no
  `Result:` line) or `:cut` when the command ended it at its bound.

      iex> alias CodingAgentFramework.SideBySide
      iex> SideBySide.kind(0, "Result: 3 passed\\n", false)
      :green
      iex> SideBySide.kind(2, "Result: 2/3 passed\\nFailed: 1 test\\n", false)
      {:red, 2}
      iex> SideBySide.kind(1, "Result: 3 passed\\n", false)
      {:warnings, 1}
      iex> SideBySide.kind(139, "==> a\\n", false)
      {:no_result, 139}
      iex> SideBySide.kind(143, "", true)
      :cut
  """
  @spec kind(integer, String.t(), boolean) :: atom | {atom, integer}
  def kind(_exit, _output, true), do: :cut
  def kind(0, output, false), do: if(result?(output), do: :green, else: {:no_result, 0})

  def kind(exit, output, false) do
    cond do
      not result?(output) -> {:no_result, exit}
      exit == 1 and not Regex.match?(~r/^Failed: /m, output) -> {:warnings, exit}
      true -> {:red, exit}
    end
  end

  defp result?(output), do: Regex.match?(~r/^Result: /m, output)

  @doc """
  The command's last line, from each app's kind, how many ran at most at once and the seconds.

      iex> alias CodingAgentFramework.SideBySide
      iex> SideBySide.last_line([{"a", :green}, {"b", {:red, 2}}], 2, 174.94)
      "==> apps: 2 run at most 2 at once, in 174.9 s; red: b (exit 2)"
      iex> SideBySide.last_line([{"a", :green}], 4, 3.0)
      "==> apps: 1 run at most 4 at once, in 3.0 s; all green"
      iex> SideBySide.last_line([{"x", {:no_result, 139}}, {"y", :cut}], 2, 9.0)
      "==> apps: 2 run at most 2 at once, in 9.0 s; no result: x (exit 139); cut: y"
  """
  @spec last_line([{String.t(), term}], pos_integer, number) :: String.t()
  def last_line(kinds, at_once, seconds) do
    head = "==> apps: #{length(kinds)} run at most #{at_once} at once, in #{fmt(seconds)} s"

    groups =
      for {label, key} <- [
            {"red", :red},
            {"warnings", :warnings},
            {"no result", :no_result},
            {"cut", :cut}
          ],
          named = for({app, k} <- kinds, key?(k, key), do: name(app, k)),
          named != [],
          do: "#{label}: #{Enum.join(named, ", ")}"

    case groups do
      [] -> head <> "; all green"
      _ -> Enum.join([head | groups], "; ")
    end
  end

  defp key?({k, _exit}, k), do: true
  defp key?(k, k), do: true
  defp key?(_, _), do: false

  defp name(app, {_k, exit}), do: "#{app} (exit #{exit})"
  defp name(app, _k), do: app

  defp fmt(seconds), do: :erlang.float_to_binary(seconds / 1, decimals: 1)

  @doc """
  The progress line a minute's tick prints, or nil when no VM wrote output since the last one, so
  a run whose VMs are all silent stays silent.

      iex> alias CodingAgentFramework.SideBySide
      iex> SideBySide.tick_line(true, 12, 60, ["caf_jobs", "caf_runs"])
      "caf.test: 12 of 60 apps done; running: caf_jobs, caf_runs"
      iex> SideBySide.tick_line(false, 12, 60, ["caf_jobs"])
      nil
  """
  @spec tick_line(boolean, non_neg_integer, pos_integer, [String.t()]) :: String.t() | nil
  def tick_line(false, _done, _all, _running), do: nil

  def tick_line(true, done, all, running),
    do: "caf.test: #{done} of #{all} apps done; running: #{Enum.join(running, ", ")}"

  @doc """
  The command in a VM of its own, as `mix caf.test` is, for a bare `elixir -pa … -e` VM: `args`
  and the environment give the options, the working directory is the root, and the VM halts with
  the exit. TERM cuts the running apps as the bound does.
  """
  @spec main([String.t()]) :: no_return
  def main(args) do
    case options(args, System.get_env()) do
      {:ok, opts} ->
        __MODULE__.Signal.forward(self())
        System.halt(run(opts, File.cwd!()))

      {:refused, reason} ->
        IO.puts("caf.test: refused: #{inspect(reason)}")
        System.halt(1)
    end
  end

  @doc """
  Compiles the umbrella at `root` once and runs each app's tests, as `opts` say, printing through
  `opts.out` (stdout by default). Answers the exit: 0 when every app is green, 2 when one is not,
  and the compile's own exit when it fails.
  """
  @spec run(opts, String.t()) :: non_neg_integer
  def run(opts, root) do
    out = Map.get(opts, :out, &IO.write/1)

    with {:ok, sh} <- program("sh"),
         {:ok, elixir} <- program("elixir"),
         {:ok, kill} <- program("kill"),
         {:ok, mix} <- program("mix"),
         0 <- compile(mix, opts, root, out) do
      apps = order(Map.get(opts, :only) || apps(root), Map.get(opts, :times, %{}))
      formatters = formatters(opts, out)
      started = System.monotonic_time(:millisecond)
      tools = %{sh: sh, elixir: elixir, kill: kill, root: root, formatters: formatters}

      kinds = loop(init(opts, apps, tools, out))
      seconds = (System.monotonic_time(:millisecond) - started) / 1_000
      out.([last_line(kinds, opts.apps, seconds), "\n"])
      if Enum.all?(kinds, fn {_app, k} -> k == :green end), do: 0, else: 2
    else
      {:refused, reason} ->
        out.(["caf.test: refused: ", inspect(reason), "\n"])
        1

      exit when is_integer(exit) ->
        exit
    end
  end

  defp program(name) do
    case System.find_executable(name) do
      nil -> {:refused, {:no_program, name}}
      path -> {:ok, path}
    end
  end

  defp apps(root) do
    for dir <- File.ls!(Path.join(root, "apps")) |> Enum.sort(),
        File.regular?(Path.join([root, "apps", dir, "mix.exs"])),
        do: dir
  end

  # The compile, once, with `--force` when asked; its output goes straight through.
  defp compile(mix, opts, root, out) do
    args =
      ["compile"] ++
        if(opts[:force], do: ["--force"], else: []) ++
        if(opts[:warnings_as_errors], do: ["--warnings-as-errors"], else: [])

    port =
      Port.open({:spawn_executable, mix}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        cd: root,
        args: args,
        env: vm_env(%{})
      ])

    compile_output(port, out, opts.timeout_ms)
  end

  defp compile_output(port, out, timeout) do
    receive do
      {^port, {:data, data}} ->
        out.(data)
        compile_output(port, out, timeout)

      {^port, {:exit_status, status}} ->
        status
    after
      timeout ->
        Port.close(port)
        out.("caf.test: the compile passed its bound\n")
        1
    end
  end

  # A formatter named by `--formatter` that is neither compiled on the code path nor defined by
  # the formatter file is left out, and said so in one line.
  defp formatters(opts, out) do
    file = opts[:formatter_file]
    defined = if file, do: defined_in(file), else: []

    {known, unknown} =
      Enum.split_with(
        Map.get(opts, :formatters, []),
        &(Code.ensure_loaded?(Module.concat([&1])) or &1 in defined)
      )

    for name <- unknown, do: out.("caf.test: formatter #{name} left out: not found\n")
    known
  end

  defp defined_in(file) do
    for [_, name] <- Regex.scan(~r/^\s*defmodule\s+([A-Z][\w.]*)/m, File.read!(file)), do: name
  end

  # The command's own variables are not passed on, so no VM starts a suite of its own.
  defp vm_env(extra) do
    removed =
      for name <- ~w(CAF_TEST_APPS CAF_TEST_TIMEOUT CAF_TEST_FORMATTER_FILE CAF_TEST_TIMES),
          do: {String.to_charlist(name), false}

    added = for {k, v} <- extra, do: {String.to_charlist(k), String.to_charlist(v)}
    [{~c"MIX_ENV", ~c"test"} | removed ++ added]
  end

  defp init(opts, apps, tools, out) do
    tick = Map.get(opts, :tick_ms, 60_000)
    Process.send_after(self(), :tick, tick)

    %{
      opts: opts,
      tools: tools,
      out: out,
      queue: apps,
      all: length(apps),
      running: %{},
      done: [],
      wrote: false,
      tick: tick,
      # :running until the bound or a stop; {:term, at} once TERM went out, KILL due at `at`;
      # {:kill, at} once KILL went out, the VMs' ends due by `at`.
      phase: :running,
      next: now() + opts.timeout_ms,
      stop_ms: Map.get(opts, :stop_ms, 30_000)
    }
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp loop(%{queue: [], running: running} = s) when map_size(running) == 0,
    do: Enum.reverse(s.done)

  defp loop(s) do
    s = start_more(s)

    receive do
      {port, {:data, data}} when is_map_key(s.running, port) ->
        loop(%{data(s, port, data) | wrote: true})

      {port, {:exit_status, status}} when is_map_key(s.running, port) ->
        {vm, running} = Map.pop(s.running, port)
        s.out.(whole(vm))
        loop(%{s | running: running, done: [{vm.app, kind(status, vm.text, vm.cut)} | s.done]})

      :tick ->
        line =
          tick_line(s.wrote, length(s.done), s.all, Enum.map(Map.values(s.running), & &1.app))

        if line, do: s.out.([line, "\n"])
        Process.send_after(self(), :tick, s.tick)
        loop(%{s | wrote: false})

      :stop ->
        loop(next_phase(%{s | phase: :running}))
    after
      max(s.next - now(), 0) -> loop(next_phase(s))
    end
  end

  # At the bound, or when the command is told to stop: no app starts any more, and each running
  # VM is cut: its group gets TERM, then KILL after `stop_ms`. A VM still there `stop_ms` after
  # the KILL is given up: its port is closed and it is named as cut.
  defp next_phase(%{phase: :running} = s) do
    signal_all(s, "-TERM")
    running = Map.new(s.running, fn {port, vm} -> {port, %{vm | cut: true}} end)
    %{s | phase: :term, queue: [], running: running, next: now() + s.stop_ms}
  end

  defp next_phase(%{phase: :term} = s) do
    signal_all(s, "-KILL")
    %{s | phase: :kill, next: now() + s.stop_ms}
  end

  defp next_phase(%{phase: :kill} = s) do
    gone = for {port, vm} <- s.running, do: Port.close(port) && {vm.app, :cut}
    %{s | running: %{}, done: Enum.reverse(gone) ++ s.done}
  end

  defp signal_all(s, sig) do
    for {_port, %{group: g}} <- s.running, g != nil do
      System.cmd(s.tools.kill, [sig, "--", "-#{g}"], stderr_to_stdout: true)
    end
  end

  defp start_more(%{phase: phase} = s) when phase != :running, do: s

  defp start_more(s) do
    if map_size(s.running) < s.opts.apps and s.queue != [] do
      [app | queue] = s.queue
      port = start(app, s)
      start_more(%{s | queue: queue, running: Map.put(s.running, port, vm(app))})
    else
      s
    end
  end

  defp vm(app), do: %{app: app, text: "", group: nil, cut: false}

  defp start(app, s) do
    t = s.tools
    watch = Application.app_dir(:caf_test, "priv/side_by_side_watch.exs")

    files =
      ["-r", watch] ++ if(s.opts[:formatter_file], do: ["-r", s.opts.formatter_file], else: [])

    test =
      ["do", "--app", app, "test", "--no-compile", "--no-deps-check"] ++
        if(s.opts[:warnings_as_errors], do: ["--warnings-as-errors"], else: []) ++
        Enum.flat_map(t.formatters, &["--formatter", &1])

    # The outer sh's job control makes the inner one lead a group of its own; the inner one says
    # its pid, the group's, before it becomes the VM.
    outer = ~S(set -m; "$@" & wait $!)
    inner = ~S(echo "caf.test group $$"; exec "$@")
    vm = [t.elixir | files] ++ ["-S", "mix" | test]

    Port.open({:spawn_executable, t.sh}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      :hide,
      cd: t.root,
      args: ["-c", outer, "sh", t.sh, "-c", inner, "sh" | vm],
      env: vm_env(%{"CAF_TEST_STOP_MS" => Integer.to_string(s.stop_ms)})
    ])
  end

  defp data(s, port, data) do
    vm = s.running[port]
    text = vm.text <> data

    vm =
      case {vm.group, Regex.run(~r/\Acaf\.test group (\d+)\n/, text)} do
        {nil, [line, group]} ->
          %{
            vm
            | group: String.to_integer(group),
              text: binary_part(text, byte_size(line), byte_size(text) - byte_size(line))
          }

        _ ->
          %{vm | text: text}
      end

    %{s | running: Map.put(s.running, port, vm)}
  end

  # An app's output, whole, under its header: `mix do --app` prints the header itself, unless the
  # VM ended before it did.
  defp whole(vm) do
    header = "==> #{vm.app}\n"
    text = if String.starts_with?(vm.text, header), do: vm.text, else: header <> vm.text
    if String.ends_with?(text, "\n"), do: text, else: text <> "\n"
  end
end
