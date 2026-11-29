defmodule CodingAgentFramework.RegistryLineTest do
  @moduledoc """
  F-347: a session's row has its newest status line reading, read from
  `<config>/framework/status/<session id>.json` in the same read as its session file.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Registry, Store, TestHost}
  alias CodingAgentFramework.Registry.Table

  setup do
    dir = TestHost.test_dir()
    File.mkdir_p!(Path.join(dir, "sessions"))
    File.mkdir_p!(Path.join([dir, "framework", "status"]))

    {:ok, reg} =
      Registry.start_link(
        programs: TestHost.programs(),
        accounts: %{"a" => dir},
        db: Path.join(dir, "registry.db")
      )

    {:ok, dir: dir, reg: reg}
  end

  test "each session's row reads its own reading; one with none reads nil", %{dir: dir, reg: reg} do
    session(dir, 11, "s-one")
    session(dir, 12, "s-two")
    session(dir, 13, "s-none")
    line(dir, "s-one", ~s({"session_id":"s-one","model":{"id":"m1"},"effort":{"level":"high"}}))
    line(dir, "s-two", ~s({"session_id": "s-two", "model": {"id": "m2"}}))

    assert {:ok, _} = Registry.read(reg)

    assert %{
             "11.json" => %{line_effort: "high", line_model: "m1"},
             "12.json" => %{line_effort: nil, line_model: "m2"},
             "13.json" => %{line_effort: nil, line_model: nil}
           } = by_file(reg)

    # A newer reading replaces it; one half written keeps the last good one.
    line(dir, "s-one", ~s({"session_id":"s-one","effort":{"level":"low"}}))
    line(dir, "s-two", ~s({"session_id": "s-two", "mod))
    assert {:ok, _} = Registry.read(reg)

    assert %{
             "11.json" => %{line_effort: "low", line_model: nil},
             "12.json" => %{line_model: "m2"}
           } = by_file(reg)
  end

  # F-356: a draw is told from another by its bytes' digest, and from when a read first found it.
  test "a reading's digest and time stay while its bytes do, and move with a new draw", ctx do
    session(ctx.dir, 31, "s-d")
    line(ctx.dir, "s-d", ~s({"session_id":"s-d","cost":{"total_duration_ms":1}}))
    assert {:ok, _} = Registry.read(ctx.reg)
    assert %{"31.json" => %{line_digest: d1, line_at: at1}} = by_file(ctx.reg)
    assert is_binary(d1) and is_integer(at1)

    assert {:ok, _} = Registry.read(ctx.reg)
    assert %{"31.json" => %{line_digest: ^d1, line_at: ^at1}} = by_file(ctx.reg)

    line(ctx.dir, "s-d", ~s({"session_id":"s-d","cost":{"total_duration_ms":2}}))
    assert {:ok, _} = Registry.read(ctx.reg)
    assert %{"31.json" => %{line_digest: d2, line_at: at2}} = by_file(ctx.reg)
    assert d2 != d1 and at2 >= at1

    # A session with no reading has neither.
    session(ctx.dir, 32, "s-n")
    assert {:ok, _} = Registry.read(ctx.reg)
    assert %{"32.json" => %{line_digest: nil, line_at: nil}} = by_file(ctx.reg)
  end

  test "a session id that is not a plain id names no file", %{dir: dir, reg: reg} do
    File.write!(Path.join(dir, "sessions/21.json"), ~s({"pid": 21, "sessionId": "../x"}))
    File.write!(Path.join([dir, "framework", "x.json"]), ~s({"effort":{"level":"high"}}))
    assert {:ok, _} = Registry.read(reg)
    assert %{"21.json" => %{line_effort: nil, session_id: "../x"}} = by_file(reg)
  end

  test "a file an earlier build made gains the columns, and its rows read nil" do
    path = Path.join(TestHost.test_dir(), "before-line.db")

    {:ok, db} =
      Store.open(path, """
      CREATE TABLE registry_sessions (
        id INTEGER PRIMARY KEY,
        host TEXT NOT NULL, account TEXT NOT NULL, file TEXT NOT NULL,
        pid INTEGER, session_id TEXT, cwd TEXT, name TEXT, name_source TEXT, status TEXT,
        version TEXT, kind TEXT, entrypoint TEXT, proc_start TEXT,
        started_at INTEGER, status_updated_at INTEGER, updated_at INTEGER,
        extra TEXT, problem TEXT, alive TEXT NOT NULL, written_at INTEGER NOT NULL,
        UNIQUE (host, account, file));
      CREATE TABLE registry_reads (
        host TEXT NOT NULL, account TEXT NOT NULL, read_at INTEGER NOT NULL,
        files INTEGER NOT NULL, problems INTEGER NOT NULL, PRIMARY KEY (host, account));
      """)

    Store.insert(db, "registry_sessions",
      host: "h",
      account: "a",
      file: "7.json",
      pid: 7,
      session_id: "s",
      alive: "live",
      written_at: 1
    )

    Store.insert(db, "registry_reads", host: "h", account: "a", read_at: 1, files: 1, problems: 0)

    {:ok, db} = Table.open(path)

    assert {:ok, %{rows: [%{pid: 7, line_effort: nil, line_model: nil, line_digest: nil}]}} =
             Table.rows(db, "h", "a")
  end

  defp session(dir, pid, id),
    do:
      File.write!(
        Path.join(dir, "sessions/#{pid}.json"),
        ~s({"pid": #{pid}, "sessionId": "#{id}"})
      )

  defp line(dir, id, text),
    do: File.write!(Path.join([dir, "framework", "status", id <> ".json"]), text)

  defp by_file(reg) do
    {:ok, %{rows: rows}} = Registry.rows(reg, "a")
    Map.new(rows, &{&1.file, &1})
  end
end
