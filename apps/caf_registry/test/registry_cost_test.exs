defmodule CodingAgentFramework.RegistryCostTest do
  @moduledoc """
  The time of one `Registry` read over many session files (F-850), run by hand with `mix test
  --only measure`. It prints its times and checks nothing a loaded host could change.

  Each session file has the keys Claude Code writes and a status line reading of about 2 KB,
  as the status line command keeps one per session. One file in four names this VM's own
  process; the others name a pid that does not run, as most of a host's old files do.
  """
  use ExUnit.Case, async: false

  alias CodingAgentFramework.{Registry, TestHost}

  @moduletag :measure
  @moduletag timeout: 600_000
  @runs 5

  for files <- [20, 300] do
    test "one read over #{files} session files" do
      files = unquote(files)
      dir = TestHost.test_dir()
      me = String.to_integer(System.pid())
      start = lstart(me)
      for n <- 1..files, do: put(dir, n, if(rem(n, 4) == 0, do: {me, start}, else: nil))
      programs = TestHost.programs()

      {:ok, reg} =
        Registry.start_link(
          programs: programs,
          accounts: %{"a" => dir},
          db: Path.join(dir, "registry.db")
        )

      {:ok, %{files: ^files}} = Registry.read(reg)
      reads = for _ <- 1..@runs, do: timed(fn -> {:ok, _} = Registry.read(reg) end)

      running =
        for _ <- 1..@runs, do: timed(fn -> {:ok, _} = Registry.running(programs, [dir]) end)

      row("#{files} files: read/2", reads)
      row("#{files} files: running/3", running)
    end
  end

  # F-898: 48 live processes of this test's own, each file with its start in clock ticks, as
  # Claude Code writes it on Linux. Every read after the first finds nothing moved.
  @tag :linux_proc
  test "one read over 48 live sessions with starts in clock ticks" do
    dir = TestHost.test_dir()

    for _ <- 1..48 do
      # `cat` waits on its stdin, and ends when this test's process closes the port.
      port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
      {:os_pid, pid} = Port.info(port, :os_pid)
      put(dir, pid, {pid, ticks(pid)})
    end

    {:ok, reg} =
      Registry.start_link(
        programs: TestHost.programs(),
        accounts: %{"a" => dir},
        db: Path.join(dir, "registry.db")
      )

    first = timed(fn -> {:ok, %{files: 48}} = Registry.read(reg) end)

    for run <- 1..3 do
      reads = for _ <- 1..@runs, do: timed(fn -> {:ok, _} = Registry.read(reg) end)
      row("48 live in ticks, load #{load()}, run #{run}: read/2", reads)
    end

    {:ok, %{rows: rows}} = Registry.rows(reg, "a")
    assert Enum.all?(rows, &(&1.alive == :live))
    row("48 live in ticks: the first read", [first])
  end

  defp ticks(pid) do
    line = File.read!("/proc/#{pid}/stat")
    line |> String.split(")") |> List.last() |> String.split() |> Enum.at(19)
  end

  defp load, do: "/proc/loadavg" |> File.read!() |> String.split() |> hd()

  # Session file `n`, live as `{pid, start}` or else of a pid that does not run, and its
  # session's status line reading.
  defp put(dir, n, live) do
    File.mkdir_p!(Path.join(dir, "sessions"))
    File.mkdir_p!(Path.join(dir, "framework/status"))
    id = "0b7c#{String.pad_leading("#{n}", 4, "0")}-1f2e-4d3c-9b8a-7f6e5d4c3b2a"
    {pid, start} = live || {3_000_000 + n, "Mon Dec 21 09:00:00 2026"}

    file = %{
      pid: pid,
      sessionId: id,
      cwd: Path.join(dir, "work/app-unit-#{n}"),
      startedAt: 1_798_000_000_000 + n,
      procStart: start,
      status: "idle",
      statusUpdatedAt: 1_798_000_100_000 + n,
      name: "app-unit-#{n}"
    }

    File.write!(Path.join([dir, "sessions", "#{n}.json"]), JSON.encode!(file))

    reading = %{
      session_id: id,
      transcript_path: Path.join(dir, "projects/app/#{id}.jsonl"),
      cwd: file.cwd,
      model: %{id: "claude-opus-5-5", display_name: "Opus 5.5"},
      effort: %{level: "high"},
      workspace: %{current_dir: file.cwd, project_dir: file.cwd},
      version: "2.1.322",
      output_style: %{name: "default"},
      cost: %{total_cost_usd: 1.25, total_duration_ms: 600_000, total_api_duration_ms: 300_000},
      context_window: %{used: 120_000, size: 1_000_000},
      exceeds_200k_tokens: false,
      padding: String.duplicate("x", 1_400)
    }

    File.write!(Path.join(dir, "framework/status/#{id}.json"), JSON.encode!(reading))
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
    IO.puts("measure: #{what}: median #{median} ms, all #{inspect(sorted, charlists: :as_lists)}")
  end
end
