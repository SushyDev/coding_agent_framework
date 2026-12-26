defmodule CodingAgentFramework.SideBySideTest do
  @moduledoc """
  The apps' tests side by side (F-916), on a stand-in umbrella in the test's own folder, never the
  real suite. Its apps: green passes, red fails one test, crash halts its VM with 139 before any
  result, hang never ends, and warn passes with a warning in its test file. The stand-in is
  compiled once, as the root's alias does before the command, and the tests take turns.

  A second stand-in, `alias`, has a copy of the real root `mix.exs`, so its alias is the one under
  test. Its app runner holds a `caf.test` task that only says its version, and its app slow
  compiles for ten minutes when `STAND_IN_SLOW` names a folder, after writing `compiling` there.
  """
  use ExUnit.Case, async: false

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.SideBySide

  doctest SideBySide

  @apps %{
    "green" => """
      test "in green" do
        File.write!(Path.join(System.fetch_env!("STAND_IN_DIR"), "green.group"),
          "\#{System.pid()} \#{String.trim(elem(System.cmd("ps", ["-o", "pgid=", "-p", System.pid()]), 0))} \#{Protocol.consolidated?(Enumerable)} \#{System.get_env("CAF_TEST_APPS", "unset")}")
      end
    """,
    "red" => """
      test "in red", do: assert(1 == 2)
    """,
    "crash" => """
      test "in crash", do: :ok
    """,
    # It ends only by the command's cut: its own bound, an hour, is past any the tests give.
    "hang" => """
      @tag timeout: 3_600_000
      test "in hang" do
        File.write!(Path.join(System.fetch_env!("STAND_IN_DIR"), "hang.pid"), System.pid())
        Process.sleep(3_600_000)
      end
    """,
    "warn" => """
      test "in warn" do
        unused = 1
      end
    """
  }

  defp runner(version) do
    """
    defmodule Mix.Tasks.Caf.Test do
      use Mix.Task
      def run(_args), do: IO.puts("runner #{version}")
    end
    """
  end

  @slow """
  defmodule Slow do
    if dir = System.get_env("STAND_IN_SLOW") do
      File.write!(Path.join(dir, "compiling"), "")
      Process.sleep(600_000)
    end
  end
  """

  defp project(base, app) do
    File.mkdir_p!(base)

    File.write!(Path.join(base, "mix.exs"), """
    defmodule #{Macro.camelize(app)}.MixProject do
      use Mix.Project
      def project, do: [app: :#{app}, version: "0.1.0", build_path: "../../_build",
        deps_path: "../../deps", lockfile: "../../mix.lock", deps: []]
    end
    """)
  end

  defp put(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  setup_all do
    root = test_dir()
    dir = Path.join(root, "out")
    File.mkdir_p!(dir)

    File.write!(Path.join(root, "mix.exs"), """
    defmodule StandIn.MixProject do
      use Mix.Project
      def project, do: [apps_path: "apps", version: "0.1.0", deps: []]
    end
    """)

    for {app, body} <- @apps do
      base = Path.join([root, "apps", app])
      project(base, app)
      File.mkdir_p!(Path.join(base, "lib"))
      File.mkdir_p!(Path.join(base, "test"))
      mod = Macro.camelize(app)

      helper = if app == "crash", do: "System.halt(139)\n", else: "ExUnit.start()\n"
      File.write!(Path.join([base, "test", "test_helper.exs"]), helper)

      File.write!(Path.join([base, "test", "#{app}_test.exs"]), """
      defmodule #{mod}Test do
        use ExUnit.Case
      #{body}
      end
      """)
    end

    # The variable the stand-ins write to; no other test reads it.
    System.put_env("STAND_IN_DIR", dir)
    on_exit(fn -> System.delete_env("STAND_IN_DIR") end)

    {text, status} =
      System.cmd("mix", ["compile"], cd: root, env: [{"MIX_ENV", "test"}], stderr_to_stdout: true)

    assert status == 0, text

    alias_root = Path.join(root, "alias")
    File.mkdir_p!(alias_root)
    File.cp!(Path.expand("../../../mix.exs", __DIR__), Path.join(alias_root, "mix.exs"))
    project(Path.join([alias_root, "apps", "runner"]), "runner")

    put(
      Path.join([alias_root, "apps", "runner", "lib", "mix", "tasks", "caf.test.ex"]),
      runner("v1")
    )

    project(Path.join([alias_root, "apps", "slow"]), "slow")
    put(Path.join([alias_root, "apps", "slow", "lib", "slow.ex"]), @slow)
    %{root: root, dir: dir, alias_root: alias_root}
  end

  # The real alias, in the second stand-in, as a whole suite with `args`.
  defp alias_suite(ctx, args, env \\ %{}) do
    env = Map.merge(%{"CAF_TEST_APPS" => "1", "CAF_TEST_TIMEOUT" => "600"}, env)
    System.cmd("mix", ["test" | args], cd: ctx.alias_root, env: env, stderr_to_stdout: true)
  end

  defp output(port, text, bound) do
    receive do
      {^port, {:data, data}} -> output(port, text <> data, bound)
      {^port, {:exit_status, status}} -> {status, text}
    after
      bound -> {:no_exit_within, bound, text}
    end
  end

  defp run(ctx, only, more \\ %{}) do
    {:ok, out} = Agent.start_link(fn -> [] end)
    opts = Map.merge(%{apps: 2, timeout_ms: scaled(120_000), only: only, stop_ms: 2_000}, more)
    opts = Map.put(opts, :out, &Agent.update(out, fn acc -> [acc | &1] end))
    exit = SideBySide.run(opts, ctx.root)
    {exit, IO.iodata_to_binary(Agent.get(out, & &1))}
  end

  defp last(text), do: text |> String.split("\n", trim: true) |> List.last()

  test "green and red: each app's output whole under its header, and the red named", ctx do
    {exit, text} = run(ctx, ["green", "red"])
    assert exit == 2
    # A VM also prints `==> <app>` for the other apps, as `compile.all` checks them under the
    # build lock, so the blocks are told apart by their own lines: red's result follows its
    # failure with no other result between them.
    assert text =~ ~r/^Result: 1 passed$/m

    assert text =~
             ~r/^  1\) test in red \(RedTest\)$(?:(?!^Result: ).)*^Result: 0\/1 passed\nFailed: 1 test$/ms

    assert text =~ ~r/^Failed: 1 test$/m
    assert last(text) =~ ~r/^==> apps: 2 run at most 2 at once, in [\d.]+ s; red: red \(exit 2\)$/
  end

  test "an app's VM leads a group of its own and reads the root's consolidated protocols", ctx do
    {0, text} = run(ctx, ["green"])
    assert last(text) =~ "; all green"
    assert text =~ ~r/^caf.test: vm cpu \d+ ms$/m

    [pid, group, consolidated, _apps] =
      String.split(File.read!(Path.join(ctx.dir, "green.group")))

    assert pid == group
    assert consolidated == "true"
    {mine, 0} = System.cmd("ps", ["-o", "pgid=", "-p", System.pid()])
    refute String.trim(mine) == group
  end

  test "a VM that ends with no result is named with its exit", ctx do
    {2, text} = run(ctx, ["crash", "green"])
    assert last(text) =~ ~r/; no result: crash \(exit 139\)$/
    assert text =~ ~r/^==> crash$/m
  end

  test "a test file's warning fails its app with --warnings-as-errors", ctx do
    {2, text} = run(ctx, ["warn"], %{warnings_as_errors: true})
    assert last(text) =~ ~r/; warnings: warn \(exit 1\)$/
  end

  test "at the bound the running app is cut and no VM of it lives on", ctx do
    File.rm(Path.join(ctx.dir, "hang.pid"))
    {2, text} = run(ctx, ["hang"], %{timeout_ms: scaled(20_000)})
    assert last(text) =~ ~r/; cut: hang$/
    vm = File.read!(Path.join(ctx.dir, "hang.pid"))
    refute alive?(vm)
  end

  test "the longest app starts first", ctx do
    {_, text} = run(ctx, ["green", "red"], %{apps: 1, times: %{"red" => 9, "green" => 1}})

    assert Regex.scan(~r/^==> (green|red)$/m, text, capture: :all_but_first) ==
             [["red"], ["green"]]
  end

  test "a formatter from the formatter file runs in each app; an unknown one is named", ctx do
    events = Path.join(ctx.dir, "events")
    File.rm(events)
    file = Path.join(ctx.dir, "formatter.exs")

    File.write!(file, """
    defmodule StandInFormatter do
      use GenServer
      def init(_opts), do: {:ok, nil}
      def handle_cast({:test_finished, test}, s) do
        line = "\#{inspect(test.module)} \#{test.name}\\n"
        File.write!(Path.join(System.fetch_env!("STAND_IN_DIR"), "events"), line, [:append])
        {:noreply, s}
      end
      def handle_cast(_event, s), do: {:noreply, s}
    end
    """)

    more = %{
      formatter_file: file,
      formatters: ["StandInFormatter", "ExUnit.CLIFormatter", "No.Such.Formatter"]
    }

    {2, text} = run(ctx, ["green", "red"], more)
    assert text =~ ~r/^caf.test: formatter No.Such.Formatter left out: not found$/m
    assert text =~ ~r/^Result: 1 passed$/m

    assert events |> File.read!() |> String.split("\n", trim: true) |> Enum.sort() ==
             ["GreenTest test in green", "RedTest test in red"]
  end

  test "a KILL of the command leaves no app's VM running", ctx do
    File.rm(Path.join(ctx.dir, "hang.pid"))
    times = Path.join(ctx.dir, "times")
    File.write!(times, "hang 100\n")
    ebin = Path.dirname(:code.which(SideBySide))
    main = "CodingAgentFramework.SideBySide.main([])"

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        cd: ctx.root,
        args: ["-c", ~S(echo "command $$"; exec "$@"), "sh", "elixir", "-pa", ebin, "-e", main],
        env: [
          {~c"CAF_TEST_APPS", ~c"1"},
          {~c"CAF_TEST_TIMEOUT", ~c"600"},
          {~c"CAF_TEST_TIMES", String.to_charlist(times)}
        ]
      ])

    assert_receive {^port, {:data, "command " <> pid}}, scaled(5_000)
    {:ok, vm} = await(fn -> File.read(Path.join(ctx.dir, "hang.pid")) end, scaled(120_000))
    {_, 0} = System.cmd("kill", ["-KILL", String.trim(pid)])
    assert_receive {^port, {:exit_status, 137}}, scaled(5_000)
    {:ok, :gone} = await(fn -> if alive?(vm), do: {:not_yet, vm}, else: {:ok, :gone} end)
  end

  test "the alias's rule: a whole suite only, with its own words refused by name" do
    env = %{"CAF_TEST_APPS" => "2", "CAF_TEST_TIMEOUT" => "60"}

    assert {:refused, {:unknown_words, ["apps/x_test.exs"]}} =
             SideBySide.options(["apps/x_test.exs"], env)

    assert {:refused, {:formatter_file_not_absolute, "f.exs"}} =
             SideBySide.options([], Map.put(env, "CAF_TEST_FORMATTER_FILE", "f.exs"))

    assert {:refused, {:formatter_file_not_there, "/no/such/f.exs"}} =
             SideBySide.options([], Map.put(env, "CAF_TEST_FORMATTER_FILE", "/no/such/f.exs"))

    assert {:refused, {:not_a_positive_whole_number, "CAF_TEST_APPS", "0"}} =
             SideBySide.options([], %{env | "CAF_TEST_APPS" => "0"})
  end

  test "the command's own variables never reach an app's VM", ctx do
    System.put_env("CAF_TEST_APPS", "9")
    on_exit(fn -> System.delete_env("CAF_TEST_APPS") end)
    File.rm(Path.join(ctx.dir, "green.group"))
    # With the variable passed on, the VM's alias, had the stand-in one, would start a suite.
    {0, text} = run(ctx, ["green"])
    refute text =~ "caf.test: refused"

    assert [_pid, _group, _consolidated, "unset"] =
             String.split(File.read!(Path.join(ctx.dir, "green.group")))
  end

  # One bound for the whole run: it counts from the command's start, so a compile that used it up
  # leaves no time to any app, and each is named.
  test "the bound counts from the command's start: past it, no app starts", ctx do
    File.rm(Path.join(ctx.dir, "green.group"))
    started = System.monotonic_time(:millisecond) - 2_000
    {2, text} = run(ctx, ["green", "red"], %{timeout_ms: 1_000, started_ms: started})
    assert last(text) =~ ~r/^==> apps: 2 run .*; cut: green, red$/
    refute File.exists?(Path.join(ctx.dir, "green.group"))
  end

  test "the alias compiles before it loads the runner: with no _build, and with an older one",
       ctx do
    File.rm_rf!(Path.join(ctx.alias_root, "_build"))
    {text, 0} = alias_suite(ctx, [])
    assert text =~ ~r/^runner v1$/m

    task = Path.join([ctx.alias_root, "apps", "runner", "lib", "mix", "tasks", "caf.test.ex"])
    File.write!(task, runner("v2, newer"))
    {text, 0} = alias_suite(ctx, [])
    assert text =~ ~r/^runner v2, newer$/m
    refute text =~ "runner v1"
  end

  test "a compile still going at the bound ends the command, and no runner starts", ctx do
    env = %{"STAND_IN_SLOW" => ctx.dir, "CAF_TEST_TIMEOUT" => "3"}
    {text, 1} = alias_suite(ctx, ["--force"], env)
    assert text =~ ~r/^caf.test: the compile passed the bound of 3 s$/m
    refute text =~ ~r/^runner v/m
  end

  test "a TERM during the compile ends the command, and no runner starts", ctx do
    marker = Path.join(ctx.dir, "compiling")
    File.rm(marker)

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        cd: ctx.alias_root,
        args: ["-c", ~S(echo "command $$"; exec "$@"), "sh", "mix", "test", "--force"],
        env: [
          {~c"CAF_TEST_APPS", ~c"1"},
          {~c"CAF_TEST_TIMEOUT", ~c"600"},
          {~c"STAND_IN_SLOW", String.to_charlist(ctx.dir)}
        ]
      ])

    assert_receive {^port, {:data, "command " <> rest}}, scaled(5_000)
    [pid | _] = String.split(rest, "\n")
    {:ok, _} = await(fn -> File.read(marker) end, scaled(120_000))
    {_, 0} = System.cmd("kill", ["-TERM", pid])
    {status, text} = output(port, rest, scaled(10_000))
    assert status == 143, text
    refute text =~ ~r/^runner v/m
  end
end
