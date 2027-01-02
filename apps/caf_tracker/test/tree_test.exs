defmodule CodingAgentFramework.Tracker.TreeTest do
  use ExUnit.Case, async: true

  alias CodingAgentFramework.Tracker.{Fold, Tree}

  doctest Tree

  @main %{id: 1, host: "h", name: "m", kind: "main", parent: nil, project: "a", account: "w"}

  test "a row of the wrong shape is named, and the others still show" do
    m = Map.merge(@main, %{status: "running", session_id: nil})

    d = %{
      id: 2,
      host: "h",
      name: "a-x",
      kind: "delegate",
      role: "delegate",
      parent: "m",
      project: "a"
    }

    d = Map.merge(d, %{account: "w", status: "running", session_id: "s"})
    rows = [%{key: 1, row: m}, %{key: 2, row: d}, %{key: 3, row: %{d | id: "two"}}]
    rows = rows ++ [%{key: 4, row: :j}, :j]
    stream = [%{key: 1, row: %{session: "s", requests: :junk, idle: true}}]
    stream = %{stream: stream, sources: %{"stream:h" => %{age: :unread}}}
    view = %{{"h", "agents"} => %{agents: rows}, {"h", "stream"} => stream, :j => :j}

    assert %{agents: [_, %{state: "idle"}], problems: [%{key: 3}], sources: s} = Tree.agents(view)
    assert s == %{"stream:h" => :unread}
  end

  # F-427b: the name Claude Code gave the session, as `Sessions` read it, beside the address.
  test "the tree shows each session's name as Claude Code gave it, nil before it is read" do
    m = Map.merge(@main, %{status: "running", session_id: nil, session_name: "App - a 2"})
    s = %{@main | id: 2, name: "n"} |> Map.merge(%{status: "running", session_id: nil})
    view = %{{"h", "agents"} => %{agents: [%{key: 1, row: m}, %{key: 2, row: s}]}}

    assert %{agents: [%{name: "m", session_name: "App - a 2"}, %{name: "n", session_name: nil}]} =
             Tree.agents(view)
  end

  # F-893: a delegate that tries a failed request again still works, and says so.
  test "a headless delegate's retry shows while it runs, and its start's errors also once gone" do
    m = Map.merge(@main, %{status: "running", session_id: nil})
    d = Map.merge(@main, %{id: 2, name: "a-x", kind: "delegate", role: "delegate", parent: "m"})
    d = Map.merge(d, %{status: "running", session_id: "s"})
    retry = %{since: 5, attempt: 2, max: 10, error: "overloaded", status: 529}

    agents = fn stream ->
      stream = Map.merge(%{session: "s", idle: false, gone: false, requests: %{}}, stream)

      Tree.agents(%{
        {"h", "agents"} => %{agents: [%{key: 1, row: m}, %{key: 2, row: d}]},
        {"h", "stream"} => %{stream: [%{key: 1, row: stream}]}
      }).agents
    end

    assert [%{retrying: nil}, %{state: "working", retrying: ^retry}] = agents.(%{retrying: retry})
    assert [_, %{state: "gone", retrying: nil}] = agents.(%{retrying: retry, gone: true})
    # A row an earlier build's reader gave has no such field.
    assert [_, %{state: "working", retrying: nil, start_errors: []}] = agents.(%{})

    # What failed to load at its start stays, once it is gone too.
    errors = [%{kind: "mcp", name: "tools", reason: "failed"}]
    assert [%{start_errors: []}, %{start_errors: ^errors}] = agents.(%{start_errors: errors})
    assert [_, %{state: "gone"} = gone] = agents.(%{start_errors: errors, gone: true})
    assert gone.start_errors == errors

    # F-974: how often its log lost its end; a row an earlier build wrote says nothing of it.
    cuts = %{count: 1, offset: 812, open: true}
    assert [%{log_cuts: nil}, %{log_cuts: ^cuts}] = agents.(%{cuts: cuts})
    assert [_, %{state: "gone", log_cuts: ^cuts}] = agents.(%{cuts: cuts, gone: true})
    assert [_, %{log_cuts: nil}] = agents.(%{cuts: %{count: 0, offset: nil, open: false}})
    assert [_, %{log_cuts: nil}] = agents.(%{})

    # F-978: a row that can't be read has a new fold's fields, which say nothing of the agent.
    bad = %{unreadable: true, start_errors: errors, cuts: cuts}
    assert [%{row_unreadable: false}, %{row_unreadable: true} = unread] = agents.(bad)
    assert %{state: "unread", start_errors: [], log_cuts: nil} = unread
    assert [_, %{row_unreadable: false}] = agents.(%{unreadable: false})
  end

  # F-884: a headless one's from its stream's row, an interactive one's from its own.
  test "a compaction shows while it runs or may run, never once its process is gone" do
    field = JSON.encode!(%{state: "running", since: 5, why: nil, start: 7})
    m = Map.merge(@main, %{status: "running", session_id: nil, started_at: 7, compacting: field})
    d = Map.merge(@main, %{id: 2, name: "a-x", kind: "delegate", role: "delegate", parent: "m"})
    d = Map.merge(d, %{status: "running", session_id: "s"})

    agents = fn main, stream ->
      stream = Map.merge(%{session: "s", idle: false, gone: false, requests: %{}}, stream)

      Tree.agents(%{
        {"h", "agents"} => %{agents: [%{key: 1, row: main}, %{key: 2, row: d}]},
        {"h", "stream"} => %{stream: [%{key: 1, row: stream}]}
      }).agents
    end

    unknown = %{state: :unknown, since: 9, why: "unread"}

    assert [
             %{compacting: %{state: :running, since: 5, trigger: nil, why: nil}},
             %{compacting: %{state: :unknown, since: 9, trigger: nil, why: "unread"}}
           ] = agents.(m, %{compacting: unknown})

    # A later start of the row; a stream seen gone; a row an earlier build's reader gave.
    assert [%{compacting: nil}, %{state: "gone", compacting: nil}] =
             agents.(%{m | started_at: 8}, %{compacting: unknown, gone: true})

    assert [_, %{compacting: nil}] = agents.(m, %{})
  end

  test "the tree names each session's transcript, nil before it has one, and each subagent's id" do
    m = Map.merge(@main, %{status: "running", session_id: "s0"})
    s = %{id: 2, host: "h", name: "n", kind: "main", parent: nil, project: "b", account: "w"}
    s = Map.merge(s, %{status: "running", session_id: nil})
    sub = %{agent_id: "g1", tool_use_id: "t1", type: "x", state: :ended, tokens: 3}
    t = %{account: "w", session_id: "s0", path: "/p/s0.jsonl", subagents: %{"t1" => sub}}

    view = %{
      {"h", "agents"} => %{agents: [%{key: 1, row: m}, %{key: 2, row: s}]},
      {"h", "transcripts"} => %{transcripts: [%{key: 1, row: t}]}
    }

    assert %{agents: [%{name: "m"} = a, %{name: "n"} = b]} = Tree.agents(view)
    assert a.transcript == "/p/s0.jsonl"
    assert [%{agent_id: "g1", type: "x"}] = a.subagents
    assert b.transcript == nil
  end

  # F-443: what a session waits on between its messages, itemized from its transcript's fold.
  test "the tree itemizes each session's open background commands and subagents until it ends" do
    m = Map.merge(@main, %{status: "running", session_id: "s0"})
    shell = %{id: "b1", summary: "mix test", started_at: 5, until: 65}
    waiting = %{id: nil, summary: "make", started_at: 9, until: nil}
    open = %{agent_id: "g1", tool_use_id: "t1", description: "Look", state: :background}
    open = Map.put(open, :started_at, "2026-12-04T09:00:00.000Z")
    ended = %{open | agent_id: "g2", tool_use_id: "t2", state: :ended}

    t = %{
      account: "w",
      session_id: "s0",
      shells: %{"tu-9" => waiting, "tu-1" => shell},
      subagents: %{"t1" => open, "t2" => ended}
    }

    view = fn row ->
      %{
        {"h", "agents"} => %{agents: [%{key: 1, row: row}]},
        {"h", "transcripts"} => %{transcripts: [%{key: 1, row: t}]}
      }
    end

    assert %{agents: [a]} = Tree.agents(view.(m))
    assert a.background_open == [shell, waiting]

    assert a.subagents_open == [
             %{id: "g1", description: "Look", started_at: 1_796_374_800_000, until: nil}
           ]

    # A session that ended waits on nothing, whatever its transcript last said.
    assert %{agents: [%{state: "gone"} = gone]} =
             Tree.agents(view.(%{m | status: "declared"}))

    assert {gone.background_open, gone.subagents_open} == {[], []}

    # No transcript read yet: nothing to itemize.
    assert %{agents: [%{background_open: [], subagents_open: []}]} =
             Tree.agents(%{{"h", "agents"} => %{agents: [%{key: 1, row: m}]}})
  end

  # F-888: the waits the framework holds for an agent, by its host and name.
  test "the tree shows each agent's held waits, oldest first, also while it is stopped" do
    m = Map.merge(@main, %{status: "stopped", session_id: nil})
    other = Map.merge(@main, %{id: 2, name: "n", status: "stopped", session_id: nil})

    wait = %{
      id: 7,
      host: "h",
      agent: "m",
      on: %{"run" => "run-7"},
      note: "land",
      state: "waiting"
    }

    wait = Map.merge(wait, %{asked_at: 5, until: 65, key: "run-7"})
    rows = [%{wait | id: 9, note: nil}, wait, %{wait | id: 8, host: "box"}, :junk]

    view = %{
      {"h", "agents"} => %{agents: [%{key: 1, row: m}, %{key: 2, row: other}]},
      {"h", "waits"} => %{
        waits: Enum.map(rows, &%{key: 1, row: &1}),
        sources: %{"waits" => %{age: 3}}
      }
    }

    assert %{agents: [%{held_waits: held}, %{held_waits: []}], sources: sources} =
             Tree.agents(view)

    assert held == [
             %{id: 7, on: %{"run" => "run-7"}, note: "land", asked_at: 5, until: 65},
             %{id: 9, on: %{"run" => "run-7"}, note: nil, asked_at: 5, until: 65}
           ]

    assert sources == %{"waits" => 3}
  end

  # Claude Code ends a process's commands on exit and writes no notification of them, so after
  # a resume (a start, which writes the row's `started_at`) the earlier process's items go.
  test "items started before the row's newest start are an earlier process's and are left out" do
    m = Map.merge(@main, %{status: "running", session_id: "s0", started_at: 1_000})
    old = %{id: "b1", summary: "make", command: "make", started_at: 900, until: nil}
    new = %{old | id: "b2", started_at: 1_100}
    sub = %{agent_id: "g1", tool_use_id: "t1", description: "Look", state: :open}
    sub = Map.put(sub, :started_at, "1970-01-01T00:00:00.900Z")
    t = %{account: "w", session_id: "s0", shells: %{"tu-1" => old, "tu-2" => new}}
    t = Map.put(t, :subagents, %{"t1" => sub})

    view = %{
      {"h", "agents"} => %{agents: [%{key: 1, row: m}]},
      {"h", "transcripts"} => %{transcripts: [%{key: 1, row: t}]}
    }

    assert %{agents: [a]} = Tree.agents(view)
    assert [%{id: "b2"}] = a.background_open
    assert a.subagents_open == []
    # The subagent's record stays.
    assert [%{agent_id: "g1", state: :open}] = a.subagents
  end

  # `mix test --timeout` counts milliseconds, so no flag is read unless the app lists it.
  test "until comes from a flag only of a program the tracker's open_work lists" do
    m = Map.merge(@main, %{status: "running", session_id: "s0"})

    shell = fn command, until ->
      %{id: "b", summary: "x", command: command, started_at: 1_000, until: until}
    end

    shells = %{
      "a" => shell.("mix test --timeout 30", nil),
      "b" => shell.("cd app && bin/check --timeout 30 | tee log", nil),
      "c" => shell.("ci-wait --wait=120; make --timeout 5", nil),
      "d" => shell.("bin/check --timeout 30", 10_000),
      "e" => shell.("bin/check --timeout 2h", nil),
      "f" => shell.("echo bin/check; make --timeout 30", nil)
    }

    t = %{account: "w", session_id: "s0", shells: shells}

    view = %{
      {"h", "agents"} => %{agents: [%{key: 1, row: m}]},
      {"h", "transcripts"} => %{transcripts: [%{key: 1, row: t}]}
    }

    ends_at = fn opts ->
      %{agents: [a]} = Tree.agents(view, opts)
      Enum.map(a.background_open, & &1.until)
    end

    assert ends_at.([]) == [nil, nil, nil, 10_000, nil, nil]

    flags = [open_work: [until_flags: [{"check", "--timeout"}, {"ci-wait", "--wait"}]]]
    assert ends_at.(flags) == [nil, 31_000, 121_000, 10_000, nil, nil]
  end

  describe "an agent on another host" do
    defp there(name, host, fence, state, more \\ %{}) do
      row = %{id: name, name: name, host: host, project: "a", parent: "m", account: "w"}
      row = Map.merge(row, %{session_id: nil, fence: fence, here: false, state: state})
      Map.merge(Map.merge(row, %{why: nil, since: nil}), more)
    end

    defp here(name, status) do
      row = %{id: 1, host: "h", name: name, kind: "delegate", role: "delegate", parent: "m"}
      Map.merge(row, %{project: "a", account: "w", session_id: nil, status: status})
    end

    defp tree(here, there, opts \\ []) do
      entries = fn rows -> for r <- rows, do: %{key: r.id, row: r} end
      hosts = there |> Enum.group_by(& &1.host) |> Map.to_list()
      view = for {h, rows} <- hosts, do: {{h, "host_agents"}, %{host_agents: entries.(rows)}}
      view = Map.new([{{"h", "agents"}, %{agents: entries.(here)}} | view])
      Tree.agents(view, Keyword.put_new(opts, :heard, fn _ -> :heard end)).agents
    end

    defp places(agents), do: for(a <- agents, do: {a.name, a.host, a.state})

    test "has the shape of one here, with its host's word on its state" do
      since = %{why: "ordered", since: 5}
      rows = [there("x", "mac", 1, "starting", since)]
      assert [one, %{host: "mac", kind: "delegate"} = other] = tree([here("b", "running")], rows)
      assert Map.keys(one) == Map.keys(other)
      assert %{state: "starting", host_state: ^since} = other
      assert one.host_state == nil
    end

    test "is unheard with its last state while its host is, and an end stays an end" do
      states = ~w(starting working idle gone unread ended)
      rows = for {s, n} <- Enum.with_index(states), do: there(s, "mac", n, s)
      agents = tree([], rows, all: true, heard: fn "mac" -> {:unheard, 9} end)

      for a <- agents, a.name in ~w(starting working idle) do
        assert a.state == "unheard"
        assert a.host_state == %{why: nil, since: 9, last: a.name}
      end

      for s <- ~w(gone unread ended), do: assert({s, "mac", s} in places(agents))
      # A tracker that was given no `heard:` vouches for no host.
      assert [%{state: "unheard"}] = tree([], [there("x", "mac", 1, "idle")], heard: nil)
    end

    test "is in the tree once: where it started last, and never beside one that lives here" do
      old = there("x", "mac", 1, "ended")
      new = there("x", "box", 2, "idle")
      assert places(tree([], [old, new], all: true)) == [{"x", "box", "idle"}]

      assert places(tree([here("x", "running")], [new])) |> Enum.map(&elem(&1, 1)) == ["h"]
      assert places(tree([here("x", "ended")], [new])) == [{"x", "box", "idle"}]
    end

    test "is left out with `hosts: false`, and one that ended here is there again" do
      ended = tree([here("x", "ended")], [there("x", "box", 2, "idle")], all: true, hosts: false)
      assert places(ended) == [{"x", "h", "ended"}]
    end

    test "does not come back from an older host once its name was started here since" do
      old = there("x", "mac", 1, "idle")
      gone_here = there("x", "box", 2, "ended", %{here: true})
      assert tree([here("x", "ended")], [old, gone_here]) == []
      assert [{"x", "h", _}] = places(tree([here("x", "ended")], [old, gone_here], all: true))
    end

    test "that ended is left out, unless all are asked for" do
      assert tree([], [there("x", "mac", 1, "ended")]) == []
      assert [%{state: "ended"}] = tree([], [there("x", "mac", 1, "ended")], all: true)
    end
  end

  test "a delegate that ended keeps its place, as ended; a starting one says so" do
    m = Map.merge(@main, %{status: "declared", session_id: nil})

    d = %{
      id: 2,
      host: "h",
      name: "a-x",
      kind: "delegate",
      role: "delegate",
      parent: "m",
      project: "a"
    }

    d = Map.merge(d, %{account: "w", status: "starting", session_id: "s"})
    gone = %{d | id: 3, name: "a-y", status: "ended"}
    rows = for {r, k} <- Enum.with_index([m, d, gone]), do: %{key: k, row: r}

    view = %{{"h", "agents"} => %{agents: rows}}

    assert %{agents: [%{name: "m", state: "gone"}, %{name: "a-x", state: "starting"}]} =
             Tree.agents(view)

    assert %{agents: [%{name: "m"}, %{name: "a-x"}, %{name: "a-y"} = y]} =
             Tree.agents(view, all: true)

    assert y.state == "ended"
  end

  # F-589: a headless turn that ended on a lost login shows as `logged_out`, not `idle`, and each
  # agent's `lost_login` stays once its row ended: a headless one's from its stream's last result,
  # an interactive one's from the look's record of the line for the row's own start.
  test "a lost login shows as logged_out, and its reason stays on the row once it ended" do
    m = Map.merge(@main, %{status: "running", session_id: nil})
    d = %{id: 2, host: "h", name: "a-x", kind: "delegate", role: "delegate", parent: "m"}
    d = Map.merge(d, %{project: "a", account: "w", status: "running", session_id: "s"})
    record = ~s({"at":9,"start":5,"reason":"expired"})
    i = %{d | id: 3, name: "a-y", role: "parent", session_id: "s3"}
    i = Map.merge(i, %{started_at: 5, logged_out: record})
    lost = %{error: "authentication_failed", text: "Not logged in · Please run /login"}

    view = fn rows, stream ->
      agents = for {r, k} <- Enum.with_index(rows), do: %{key: k, row: r}
      stream = [%{key: 1, row: Map.merge(%{session: "s", idle: true, gone: false}, stream)}]
      %{{"h", "agents"} => %{agents: agents}, {"h", "stream"} => %{stream: stream}}
    end

    assert %{agents: [main, x, y]} = Tree.agents(view.([m, d, i], %{last_result: lost}))
    assert {x.state, x.lost_login} == {"logged_out", "logged_out"}
    assert y.lost_login == "expired"
    assert main.lost_login == nil

    # Ended, both keep the reason; the process gone, the stream says so, its result kept.
    ended = [m, %{d | status: "ended"}, %{i | status: "ended"}]

    assert %{agents: [_, %{state: "ended", lost_login: "logged_out"}, %{lost_login: "expired"}]} =
             Tree.agents(view.(ended, %{gone: true, last_result: lost}), all: true)

    # A turn that ended on anything else, and a record of an earlier start, give none.
    done = %{is_error: false, text: "done"}
    later = %{i | started_at: 6}

    assert %{agents: [_, %{state: "idle", lost_login: nil}, %{lost_login: nil}]} =
             Tree.agents(view.([m, d, later], %{last_result: done}))
  end

  # One read of the session file, for a person to see; the view holds no waiter. The files are
  # the `Registry` rows as the fold shows them (F-153's new-6: a view drawn in another shape
  # read every main session `unread` in the first end-to-end run). An interactive delegate is
  # read by its file too, as it has no `Stream` row.
  test "a main session's and an interactive delegate's state is their session file's" do
    start = "Tue Nov 17 09:00:00 2026"
    m = Map.merge(@main, %{status: "running", session_id: "s0", pid: 7, proc_start: start})
    d = %{id: 2, host: "h", name: "a-x", kind: "delegate", role: "parent", parent: "m"}
    d = Map.merge(d, %{project: "a", account: "w", status: "running", session_id: "s1"})
    d = Map.merge(d, %{pid: 9, proc_start: "Tue Nov 17 09:05:00 2026"})
    file = %{id: 1, host: "h", account: "w", pid: 7, proc_start: start, alive: :live}

    files = [
      %{file | id: 2, pid: 8},
      %{file | id: 1},
      %{file | id: 3, pid: 9, proc_start: d.proc_start}
    ]

    agents = %{agents: [%{key: 1, row: m}, %{key: 2, row: d}]}

    view = fn statuses ->
      rows = Enum.zip_with(files, statuses, &Map.put(&1, :status, &2))

      {fold, _} =
        Fold.new()
        |> Fold.source("registry:h:w", {"h", "w"}, :sessions)
        |> Fold.read("registry:h:w", :all, {:ok, %{read_at: 1, rows: rows}})

      Map.put(Fold.view(fold, 2), {"h", "agents"}, agents)
    end

    assert %{
             agents: [
               %{name: "m", state: "working", subagents: []},
               %{name: "a-x", state: "idle"}
             ]
           } =
             Tree.agents(view.(["idle", "busy", "idle"]))

    assert %{agents: [%{state: "idle"}, %{state: "waiting"}]} =
             Tree.agents(view.(["busy", "idle", "waiting"]))

    assert %{agents: [%{state: "unread"}, %{state: "unread"}]} =
             Tree.agents(%{{"h", "agents"} => agents})
  end

  # F-1105: the view tells the framework's own side question from a dialog, by the `waitingFor`
  # the fold keeps and the clock its caller gives.
  test "the framework's own side question is no wait on a screen" do
    start = "Tue Nov 17 09:00:00 2026"
    aside = ~s({"start":5,"question":"Say OK.","status":"idle","at":10,"until":20})
    m = Map.merge(@main, %{status: "running", session_id: "s0", pid: 7, proc_start: start})
    m = Map.merge(m, %{started_at: 5, aside: aside})
    file = %{id: 1, host: "h", account: "w", pid: 7, proc_start: start, alive: :live}
    file = Map.merge(file, %{status: "waiting", status_updated_at: 12})

    state = fn waiting_for, opts ->
      rows = [Map.put(file, :extra, %{"waitingFor" => waiting_for})]

      {fold, _} =
        Fold.new()
        |> Fold.source("registry:h:w", {"h", "w"}, :sessions)
        |> Fold.read("registry:h:w", :all, {:ok, %{read_at: 1, rows: rows}})

      view = Map.put(Fold.view(fold, 2), {"h", "agents"}, %{agents: [%{key: 1, row: m}]})
      %{agents: [%{state: state}]} = Tree.agents(view, opts)
      state
    end

    assert state.("dialog open", now: 15) == "idle"
    assert state.("dialog open", now: 20) == "waiting"
    assert state.("dialog open", []) == "waiting"
    assert state.("permission prompt", now: 15) == "waiting"
  end

  # F-180: no session file exists while a startup dialog is shown, so a builder on one read as
  # `unread`; its row says `dialog`, and the view says so, with the dialog it waits on.
  test "a session on a startup dialog is `dialog`, never idle, and names the dialog" do
    m = Map.merge(@main, %{status: "running", session_id: "s0"})
    d = %{id: 2, host: "h", name: "a-x", kind: "delegate", role: "parent", parent: "m"}

    shown =
      ~s({"kind":"trust","options":["No, exit","Yes, I trust this folder"],"selected":"No, exit"})

    d = Map.merge(d, %{project: "a", account: "w", status: "dialog", session_id: nil})
    d = Map.merge(d, %{dialog: shown, answers: nil})
    view = %{{"h", "agents"} => %{agents: [%{key: 1, row: m}, %{key: 2, row: d}]}}

    assert %{agents: [_, %{name: "a-x", state: "dialog", waits_on: [waits]}]} = Tree.agents(view)
    assert waits == %{dialog: :trust, options: ["No, exit", "Yes, I trust this folder"]}

    # A row whose dialog cannot be read still says `dialog`.
    rows = [%{key: 1, row: m}, %{key: 2, row: %{d | dialog: "x"}}]
    view = put_in(view, [{"h", "agents"}, :agents], rows)
    assert %{agents: [_, %{state: "dialog", waits_on: []}]} = Tree.agents(view)
  end
end
