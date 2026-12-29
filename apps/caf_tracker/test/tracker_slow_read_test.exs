defmodule CodingAgentFramework.TrackerSlowReadTest do
  @moduledoc """
  The `Tracker`'s line for a slow first read (F-856): a source whose first read at the start
  took longer than `slow_read:` ms is logged with its topic, the ms its read and its fold took,
  and its rows; a faster one is not. The log is captured for every process of the VM, so only
  the lines of this test's `Tracker` are read, by its pid.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{TestHost, Tracker, TrackerSetup}
  alias CodingAgentFramework.Registry.Table
  alias CodingAgentFramework.Tracker.TableSource

  setup do
    path = Path.join(TestHost.test_dir(), "r.db")
    {:ok, db} = Table.open(path)
    changes = for n <- 1..3, do: {:put, "#{n}.json", %{session_id: "s#{n}"}}
    {:ok, _} = Table.write(db, "h", "a", changes, %{read_at: 1, files: 3, problems: 0})
    %{path: path}
  end

  defp lines(ctx, slow_read) do
    sources =
      for a <- ~w(a never), do: {TableSource, table: Table, db: ctx.path, host: "h", account: a}

    me = self()

    log =
      capture_log([level: :warning, format: "$metadata$message\n", metadata: [:pid]], fn ->
        opts = [sources: sources, slow_read: slow_read, timer: false]
        t = TrackerSetup.loaded(opts, &start_supervised!({Tracker, &1}))
        send(me, {:tracker, t})
      end)

    assert_received {:tracker, t}

    log
    |> String.split("\n")
    |> Enum.filter(&String.contains?(&1, "pid=#{:erlang.pid_to_list(t)} "))
  end

  test "a first read past the limit is one line with its topic, times and rows", ctx do
    lines = lines(ctx, 0)

    assert [line] = Enum.filter(lines, &(&1 =~ "registry:h:a "))
    assert line =~ ~r/first read of registry:h:a took \d+ ms: read \d+ ms, fold \d+ ms, 3 rows/

    # A source never read has no rows, and says what it read.
    assert [never] = Enum.filter(lines, &(&1 =~ "registry:h:never "))
    assert never =~ "no rows: :unread"
    assert length(lines) == 2
  end

  test "a first read under the limit logs nothing", ctx do
    assert lines(ctx, 600_000) == []
  end
end
