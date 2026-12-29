defmodule CodingAgentFramework.RegistryWaitTest do
  @moduledoc """
  How long a `Registry` call waits behind reads (F-847), run by hand with `mix test --only
  measure`. It prints its times and checks nothing a loaded host could change.

  With a stand-in `ps` that takes `@slow` ms after its answer, it times one read alone;
  `rows/3` while a read runs; `n` reads asked at once; and `rows/3` while a turn in flight makes
  the timer read every `follow:` ms. With the host's own programs it times the parts of one read
  over `f` session files: the shell that lists and reads the files, the one `ps`, and the parse
  and write.
  """
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{Holder, Programs, Registry, TestHost}

  @moduletag :measure
  @moduletag timeout: 600_000
  @slow 500
  @waiting 4

  test "a call waits behind a slow read, and reads asked together run one after another" do
    dir = TestHost.test_dir()
    me = String.to_integer(System.pid())
    put(dir, 1, me, "idle")
    programs = TestHost.programs(TestHost.host(), %{ps: slow_ps(dir)})
    reg = start(dir, programs: programs)

    alone = for _ <- 1..3, do: timed(fn -> {:ok, _} = Registry.read(reg) end)
    row("one read alone", alone)

    # `rows` asked once the read is in its `ps`, as the stand-in announces.
    File.rm(Path.join(dir, "reading"))
    read = Task.async(fn -> timed(fn -> Registry.read(reg) end) end)
    {:ok, _} = TestHost.await(fn -> if File.exists?(Path.join(dir, "reading")), do: {:ok, 1} end)
    rows = timed(fn -> {:ok, _} = Registry.rows(reg, "a") end)
    Task.await(read, TestHost.scaled(60_000))
    row("rows during a read", [rows])

    # `@waiting` reads asked at once: each one's time from its own ask.
    tasks = for _ <- 1..@waiting, do: Task.async(fn -> timed(fn -> Registry.read(reg) end) end)
    together = tasks |> Task.await_many(TestHost.scaled(60_000)) |> Enum.sort()
    row("#{@waiting} reads asked at once", together)
  end

  test "rows waits behind the timer's reads while a turn is in flight" do
    dir = TestHost.test_dir()
    me = String.to_integer(System.pid())
    put(dir, 1, me, "busy")
    programs = TestHost.programs(TestHost.host(), %{ps: slow_ps(dir)})
    reg = start(dir, programs: programs, interval: 60_000, follow: 200)
    {:ok, _} = Registry.read(reg)

    # Back to back for about 10 s: the share of calls that met a read, and how long they waited.
    until = System.monotonic_time(:millisecond) + 10_000
    times = sample(reg, until, [])
    met = Enum.filter(times, &(&1 >= 50))
    row("rows, follow 200 ms, all calls (#{length(times)})", times)
    row("rows, follow 200 ms, calls that met a read (#{length(met)})", met)
  end

  for files <- [1, 20] do
    test "the parts of one read over #{files} session files, with the host's programs" do
      files = unquote(files)
      dir = TestHost.test_dir()
      me = String.to_integer(System.pid())
      for n <- 1..files, do: put(dir, n, me, "idle", true)
      programs = TestHost.programs()
      reg = start(dir, programs: programs)
      {:ok, _} = Registry.read(reg)
      {:ok, paths} = Programs.take(programs, [:sh, :env, :ps])
      opts = Map.to_list(paths) ++ [timeout: TestHost.scaled(10_000), proc: "/proc"]
      start = lstart(me)

      runs = 5
      reads = for _ <- 1..runs, do: timed(fn -> {:ok, _} = Registry.read(reg) end)

      running =
        for _ <- 1..runs, do: timed(fn -> {:ok, _} = Registry.running(programs, [dir]) end)

      ps =
        for _ <- 1..runs,
            do: timed(fn -> Holder.Process.liveness(TestHost.host(), [{me, start}], opts) end)

      row("#{files} files: whole read (shell, ps, parse, write)", reads)
      row("#{files} files: shell and ps, no write (running/3)", running)
      row("#{files} files: the one ps", ps)
    end
  end

  defp sample(reg, until, times) do
    if System.monotonic_time(:millisecond) >= until do
      Enum.sort(times)
    else
      t = timed(fn -> {:ok, _} = Registry.rows(reg, "a") end)
      sample(reg, until, [t | times])
    end
  end

  # Marks that a read is in its `ps`, answers, then takes `@slow` ms. A read runs one `ps`.
  defp slow_ps(dir) do
    slow = Path.join(dir, "slow-ps")
    [sh, ps, sleep] = Enum.map([:sh, :ps, :sleep], &TestHost.program!/1)
    seconds = @slow / 1000

    File.write!(slow, """
    #!#{sh}
    : > "#{dir}/reading"
    #{ps} "$@"; s=$?; #{sleep} #{seconds}; exit $s
    """)

    File.chmod!(slow, 0o755)
    slow
  end

  defp start(dir, opts) do
    opts =
      Keyword.merge(
        [accounts: %{"a" => dir}, db: Path.join(dir, "registry.db"), notify: fn _ -> :ok end],
        opts
      )

    {:ok, reg} = Registry.start_link(opts)
    reg
  end

  # Session file `n`, and with `line` its status line reading, as a live session has.
  defp put(dir, n, pid, status, line \\ false) do
    File.mkdir_p!(Path.join(dir, "sessions"))
    id = "s#{n}"
    file = %{pid: pid, sessionId: id, procStart: lstart(pid), status: status}
    File.write!(Path.join([dir, "sessions", "#{n}.json"]), JSON.encode!(file))

    if line do
      File.mkdir_p!(Path.join(dir, "framework/status"))
      reading = %{model: %{id: "opus"}, effort: %{level: "high"}, session_id: id}
      File.write!(Path.join(dir, "framework/status/#{id}.json"), JSON.encode!(reading))
    end
  end

  defp lstart(pid) do
    {out, 0} =
      System.cmd(TestHost.program!(:ps), ["-o", "lstart=", "-p", "#{pid}"],
        env: [{"LC_ALL", "C"}, {"TZ", "UTC"}]
      )

    out |> String.trim() |> String.split() |> Enum.join(" ")
  end

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    fun.()
    System.monotonic_time(:millisecond) - started
  end

  defp row(what, times) do
    sorted = Enum.sort(times)
    median = Enum.at(sorted, div(length(sorted), 2))

    IO.puts(
      "measure: #{what}: median #{median} ms, all #{inspect(sorted, limit: 12, charlists: :as_lists)}"
    )
  end
end
