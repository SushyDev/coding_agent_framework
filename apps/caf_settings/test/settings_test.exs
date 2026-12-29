defmodule CodingAgentFramework.SettingsTest do
  # F-895: the part writes each new declaration and stores what each running session does with
  # it. The sessions are rows, and a post is an intake row: no process stands for them.
  use ExUnit.Case, async: true
  doctest CodingAgentFramework.Settings.Table

  import CodingAgentFramework.TestHost, only: [state_of: 1, scaled: 1, test_dir: 0]
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Accounts, Intake, Sessions, Settings, Store}
  alias CodingAgentFramework.Accounts.{Declared, LiveKeys}
  alias CodingAgentFramework.Settings.Table

  @key "idleCompaction"

  setup do
    home = Path.join(test_dir(), "settings-#{System.unique_integer([:positive])}")
    {:ok, accounts} = Accounts.new(home, ["work", "spare"])
    db = Path.join(home, "caf.db")
    File.mkdir_p!(home)
    {:ok, agents} = Sessions.Table.open(db)
    {:ok, intake} = Intake.Table.open(db)
    Intake.Table.start(intake, "ws", 1, 0)
    at = %{db: db, host: "ws"}
    {:ok, declared} = Declared.start(at, %{@key => true}, %{}, now())
    ctx = %{accounts: accounts, agents: agents, intake: intake, at: at, home: home}

    for name <- ["work", "spare"],
        do: {:ok, _} = Accounts.prepare(accounts, name, data(ctx, declared))

    {:ok, ctx}
  end

  defp now, do: System.os_time(:millisecond)

  defp data(ctx, declared) do
    back = &Table.take_back(&1, "ws", &2, &3)

    %{
      settings: declared.settings,
      live: Map.merge(ctx.at, %{rev: declared.rev, taken_back: back})
    }
  end

  defp start!(ctx, opts \\ []) do
    test = self()

    defaults = [
      accounts: ctx.accounts,
      names: ["work", "spare"],
      check: &{:ok, &1},
      write: &Accounts.apply_declared(ctx.accounts, &1, data(ctx, &2)),
      notify: &send(test, {:cue, &1})
    ]

    opts = Map.to_list(ctx.at) ++ Keyword.merge(defaults, opts)
    start_supervised!({Settings, opts})
  end

  # A session that runs since before anything was written.
  defp agent!(ctx, name, more \\ []) do
    fields = %{host: "ws", name: name, socket: name, account: "work", session_id: "s-" <> name}
    record = ~s({"form":2,"declared":{},"own":[]})
    fields = Map.merge(fields, %{launch_settings: record, release: "2.1.354", cwd: ctx.home})
    id = Sessions.Table.starting(ctx.agents, Map.merge(fields, Map.new(more[:row] || [])))
    status = [status: "running", started_at: more[:started_at] || 1]
    Sessions.Table.update(ctx.agents, id, status)
    id
  end

  defp post!(ctx, part, name, event \\ "ConfigChange") do
    data = JSON.encode!(%{source: "user_settings", file_path: user(ctx)})
    key = "k#{System.unique_integer([:positive])}"
    row = %{key: key, event: event, session_id: "s-" <> name, data: data, problem: nil, hold: nil}
    {:new, id} = Intake.Table.insert(ctx.intake, "ws", "work", row, now() + 1)
    Settings.cue(part, %{topic: "intake:ws:work", ids: [id]})
    id
  end

  defp user(ctx) do
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    Path.join(dir, "settings.json")
  end

  defp held(ctx), do: ctx |> user() |> File.read!() |> JSON.decode!() |> Map.get(@key)

  defp write!(ctx, value) do
    file = ctx |> user() |> File.read!() |> JSON.decode!() |> Map.put(@key, value)
    File.write!(user(ctx), JSON.encode!(file))
  end

  # Waits by the part's own cue, then reads the row.
  defp answer(ctx, name, wanted) do
    {:ok, rows} = Table.answers(ctx.at)

    if rows[name] != nil and wanted.(rows[name].answers) do
      rows[name]
    else
      assert_receive {:cue, %{topic: "settings:ws"}}, scaled(20_000)
      answer(ctx, name, wanted)
    end
  end

  test "an act reaches the file, and each session is applied by its own post", ctx do
    agent!(ctx, "m1")
    agent!(ctx, "m2")
    part = start!(ctx)

    assert Settings.declare(part, %{@key => false}, "operator") == {:ok, 2}
    assert %{rev: 2, answers: :judging} = answer(ctx, "m1", fn _ -> held(ctx) == false end)

    id = post!(ctx, part, "m1")
    row = answer(ctx, "m1", &is_list/1)
    assert [{:applied, [@key], {:post, ^id, at}}] = row.answers
    assert row.live == %{@key => %{"value" => false, "since" => at, "by" => id}}
    assert {:ok, %{"m2" => %{answers: :judging}}} = Table.answers(ctx.at)
  end

  test "a set-back takes applied back, and a contested key reads overridden", ctx do
    agent!(ctx, "m1")
    part = start!(ctx)
    post!(ctx, part, "m1")
    assert %{answers: [{:applied, _, _}]} = answer(ctx, "m1", &is_list/1)

    write!(ctx, false)
    post!(ctx, part, "m1", "Stop")
    # The value is back, and the post from before it is no evidence.
    row = answer(ctx, "m1", &(&1 == :judging))
    assert held(ctx) == true
    assert row.live[@key]["value"] == true

    # Two more are set back; the next one is contested, and the file is left alone.
    for _ <- 1..3 do
      write!(ctx, false)
      post!(ctx, part, "m1", "Stop")
      settled(part)
    end

    path = user(ctx)
    row = answer(ctx, "m1", &match?([{:overridden, _}], &1))
    assert row.answers == [{:overridden, [{@key, path, :contested}]}]
    assert held(ctx) == false

    # The same value declared again starts anew.
    assert {:ok, 2} = Settings.declare(part, %{@key => true}, "operator")
    settled(part)
    assert held(ctx) == true
    assert {:ok, %{"m1" => %{rev: 2, answers: :judging}}} = Table.answers(ctx.at)
  end

  # The part has run every pass its cues asked for.
  defp settled(part) do
    s = state_of(part)

    if s.pass do
      ref = Process.monitor(s.pass.pid)
      assert_receive {:DOWN, ^ref, _, _, _}, scaled(20_000)
      settled(part)
    end
  end

  # F-1053: the pass that sets a live key back raises this one too.
  test "a file replaced while the tree runs gets back how long chats are kept", ctx do
    days = "cleanupPeriodDays"
    agent!(ctx, "m1")
    {:ok, _} = Declared.start(ctx.at, %{@key => true, days => 3650}, %{}, now())
    part = start!(ctx)
    # F-1055: an act may not name it, and keeps what the config declared.
    assert {:ok, 3} = Settings.declare(part, %{@key => true}, "operator")
    settled(part)

    for lost <- [%{}, %{days => 30}] do
      File.write!(user(ctx), JSON.encode!(lost))
      post!(ctx, part, "m1", "Stop")
      settled(part)
      assert %{^days => 3650} = ctx |> user() |> File.read!() |> JSON.decode!()
    end
  end

  test "a declaration that comes during a pass replaces it: the older is never told applied",
       ctx do
    agent!(ctx, "m1")
    test = self()

    write = fn account, declared ->
      send(test, {:writing, declared.rev, account, self()})
      receive do: (:go -> :ok), after: (scaled(20_000) -> :ok)
      Accounts.apply_declared(ctx.accounts, account, data(ctx, declared))
    end

    part = start!(ctx, write: write, names: ["work"])
    assert_receive {:writing, 1, "work", first}, scaled(20_000)
    # The pass is held, and the call still answers.
    assert {:ok, 2} = Settings.declare(part, %{@key => false}, "one")
    assert {:ok, 3} = Settings.declare(part, %{@key => true}, "two")
    post!(ctx, part, "m1")
    send(first, :go)

    assert_receive {:writing, 3, "work", second}, scaled(20_000)
    # The first pass had a post for its value, and stored nothing.
    assert Table.answers(ctx.at) == {:ok, %{}}
    assert {:ok, %{replaced: :replaced}} = Declared.get(ctx.at, 2)
    send(second, :go)
    assert %{rev: 3} = answer(ctx, "m1", fn _ -> true end)
  end

  test "no post by the deadline is unknown, and a later post still counts", ctx do
    agent!(ctx, "m1")
    part = start!(ctx, deadline: 50)
    assert %{answers: [{:unknown, :no_read_back}]} = answer(ctx, "m1", &is_list/1)
    post!(ctx, part, "m1")
    assert %{answers: [{:applied, _, _}]} = answer(ctx, "m1", &match?([{:applied, _, _}], &1))
  end

  test "a session that begins to run is judged, and one that ended loses its row", ctx do
    part = start!(ctx)
    settled(part)
    id = agent!(ctx, "m1", started_at: now() + 1)
    Settings.cue(part, %{topic: "sessions:ws", ids: [id]})
    assert %{answers: [{:applied, [@key], {:start, _}}]} = answer(ctx, "m1", &is_list/1)

    Sessions.Table.update(ctx.agents, id, status: "ended")
    Settings.cue(part, %{topic: "sessions:ws", ids: [id]})
    assert_receive {:cue, %{ids: ["m1"]}}, scaled(20_000)
    settled(part)
    assert Table.answers(ctx.at) == {:ok, %{}}
  end

  test "a key written late is applied, however many posts came since another was written", ctx do
    agent!(ctx, "m1")
    late = "awaySummaryEnabled"
    part = start!(ctx)
    settled(part)

    for n <- 1..201 do
      data = JSON.encode!(%{source: "user_settings", file_path: user(ctx)})
      row = %{key: "old#{n}", event: "ConfigChange", session_id: "s-m1", data: data}
      row = Map.merge(row, %{problem: nil, hold: nil})
      Intake.Table.insert(ctx.intake, "ws", "work", row, now() + 1)
    end

    assert {:ok, 2} = Settings.declare(part, %{@key => true, late => false}, "operator")
    settled(part)
    id = post!(ctx, part, "m1")

    given =
      &(is_list(&1) and Enum.any?(&1, fn a -> match?({:applied, [^late], {_, ^id, _}}, a) end))

    answer(ctx, "m1", given)
  end

  test "a dropped key is unknown to a session until its post after the removal", ctx do
    agent!(ctx, "m1")
    part = start!(ctx, deadline: 50)
    post!(ctx, part, "m1")
    answer(ctx, "m1", &match?([{:applied, _, _}], &1))

    assert {:ok, 2} = Settings.declare(part, %{}, "operator")
    gone = [{:unknown, {:not_declared, @key}}]
    assert %{rev: 2} = answer(ctx, "m1", &(&1 == gone))
    assert held(ctx) == nil

    post!(ctx, part, "m1")
    assert %{rev: 2} = answer(ctx, "m1", &(&1 == []))
  end

  test "another host's sessions and cues are not its own", ctx do
    agent!(ctx, "far", row: [host: "other"])
    part = start!(ctx)
    settled(part)
    assert Table.answers(ctx.at) == {:ok, %{}}
    Settings.cue(part, %{topic: "intake:other:work", ids: [1]})
    Settings.cue(part, %{topic: "intake:ws:work:waiters", ids: ["s-far"]})
    assert state_of(part).pass == nil
  end

  test "the project's file and a person's own hook are read from the disk", ctx do
    agent!(ctx, "m1")
    agent!(ctx, "m2", row: [cwd: Path.join(ctx.home, "w2")])
    folder = Path.join(ctx.home, ".claude")
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "settings.json"), ~s({"idleCompaction":false}))
    File.write!(Path.join(folder, "settings.local.json"), ~s({"idleCompaction":false}))
    hooked = Path.join(ctx.home, "w2/.claude")
    File.mkdir_p!(hooked)
    File.write!(Path.join(hooked, "settings.json"), ~s({"hooks":{"ConfigChange":[{}]}}))
    start!(ctx)

    local = Path.join(folder, "settings.local.json")
    assert answer(ctx, "m1", &is_list/1).answers == [{:overridden, [{@key, local, :project}]}]
    assert answer(ctx, "m2", &is_list/1).answers == [{:unknown, :other_hook}]
  end

  test "a refused act stores nothing", ctx do
    part = start!(ctx, check: fn _ -> {:refused, :by_the_config} end)
    refused = {:refused, {:config_only, ["env", "hooks"]}}
    assert Settings.declare(part, %{"hooks" => %{}, "env" => %{}}, "op") == refused
    assert Settings.declare(part, %{@key => false}, "op") == {:refused, :by_the_config}
    refused = {:refused, {:config_only, ["cleanupPeriodDays"]}}
    assert Settings.declare(part, %{"cleanupPeriodDays" => 4000}, "op") == refused
    assert {:ok, %{rev: 1}} = Declared.newest(ctx.at)
  end

  test "an account whose settings.json is no JSON object says why, and keeps its file", ctx do
    agent!(ctx, "m1")
    File.write!(user(ctx), "[")
    start!(ctx)
    why = {:not_settings, user(ctx)}
    assert answer(ctx, "m1", &is_list/1).answers == [{:unknown, why}]
    assert File.read!(user(ctx)) == "["
  end

  test "a pass that hangs or crashes is ended and logged, and the part goes on", ctx do
    agent!(ctx, "m1")
    test = self()
    calls = :counters.new(1, [])

    write = fn account, declared ->
      :counters.add(calls, 1, 1)

      case :counters.get(calls, 1) do
        1 -> Process.sleep(:timer.minutes(5))
        2 -> raise "broken"
        _ -> Accounts.apply_declared(ctx.accounts, account, data(ctx, declared))
      end
    end

    log =
      capture_log(fn ->
        # A real pass keeps this bound on a loaded host too.
        part = start!(ctx, write: write, names: ["work"], bound: scaled(2_000), deadline: 200)
        send(test, {:row, answer(ctx, "m1", fn _ -> true end)})
        assert Process.alive?(part)
      end)

    assert_received {:row, %{rev: 1}}
    assert log =~ "killed"
    assert log =~ "RuntimeError"
    refute log =~ "broken"
  end

  test "a crash names its place in the log, and never a value it was called with", ctx do
    agent!(ctx, "m1")
    calls = :counters.new(1, [])

    # What a real `write:` builds holds the hooks' secret.
    write = fn account, declared ->
      :counters.add(calls, 1, 1)
      secret = %{intake: %{secret: "marked-secret"}}

      case :counters.get(calls, 1) do
        # Captured, so the compiler does not warn of the call that is meant to fail.
        1 -> Function.capture(__MODULE__, :no_clause, 1).(secret)
        2 -> Function.capture(__MODULE__, :not_defined, 1).(secret)
        3 -> exit({:noproc, {GenServer, :call, [secret]}})
        4 -> throw(secret)
        _ -> Accounts.apply_declared(ctx.accounts, account, data(ctx, declared))
      end
    end

    log =
      capture_log(fn ->
        start!(ctx, write: write, names: ["work"], deadline: 50)
        answer(ctx, "m1", fn _ -> true end)
      end)

    assert log =~ "FunctionClauseError"
    assert log =~ "SettingsTest.no_clause/1"
    assert log =~ "settings_test.exs:"
    assert log =~ "UndefinedFunctionError"
    assert log =~ "SettingsTest.not_defined/1"
    assert log =~ "{:crashed, :exit, nil"
    assert log =~ "{:crashed, :throw, nil"
    refute log =~ "marked-secret"
  end

  def no_clause(%{never: true}), do: :ok

  test "a pass that finds nothing new writes no file and no row", ctx do
    agent!(ctx, "m1")
    part = start!(ctx)
    post!(ctx, part, "m1")
    answer(ctx, "m1", &is_list/1)
    {:ok, dir} = Accounts.config_dir(ctx.accounts, "work")
    files = [user(ctx) | Path.wildcard(Path.join(dir, "framework/*.json"))]
    # A read moves the read time, so that one says nothing about a write.
    stats = fn -> Enum.map(files, &%{File.stat!(&1) | atime: nil}) end
    before = {stats.(), Table.answers(ctx.at), LiveKeys.read(at_work(ctx))}

    post!(ctx, part, "m1", "Stop")
    settled(part)

    assert {stats.(), Table.answers(ctx.at), LiveKeys.read(at_work(ctx))} == before
  end

  defp at_work(ctx), do: Map.put(ctx.at, :account, "work")

  test "a store of an earlier build gains the table at the first answer", ctx do
    assert Table.answers(ctx.at) == {:ok, %{}}
    row = %{account: "work", started_at: 1, rev: 1, answers: [], live: %{}, judged_at: 1}
    assert Table.put(ctx.at, 1, ["m1"], %{"m1" => row}) == {:ok, ["m1"]}
    assert Table.answers(ctx.at) == {:ok, %{"m1" => row}}
    # An answer to a declaration that is not the newest is not stored.
    {:ok, 2} = Declared.act(ctx.at, %{}, "op", 2)
    assert Table.put(ctx.at, 1, ["m1"], %{"m1" => row}) == {:ok, :replaced}
    assert {:ok, %{"m1" => %{answers: :judging}}} = Table.answers(ctx.at)
    assert Store.busy_bound() < 10_000
  end
end
