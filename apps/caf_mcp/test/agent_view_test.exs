defmodule CodingAgentFramework.MCP.AgentViewTest do
  # The agent's view of the tree (F-436) on a tree shaped as F-428 sampled one: a main session
  # and five delegates on three accounts of one host, one delegate with two subagents.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.MCP
  alias CodingAgentFramework.MCP.AgentView

  doctest AgentView

  # F-982: `Sessions.Agents.move/1` reads a phase a later build wrote as `{:unknown, text}`.
  test "a move in an unknown phase is shown as such, in the line and in the detail" do
    move = %{phase: {:unknown, "f982 packing"}, to: "spare", waits: nil}
    assert AgentView.line(%{name: "a", move: move}, 0) =~ "move=unknown(f982 packing)"
    assert %{"phase" => %{"unknown" => "f982 packing"}} = MCP.json(AgentView.move(move, 0))
  end

  @now 1_796_000_000_000
  @none %{count: 0, since: nil, source: "stream", groups: nil}

  defp agent(name, fields) do
    Map.merge(
      %{
        name: name,
        kind: "delegate",
        project: "app",
        parent: "main",
        account: "work",
        state: "idle",
        waits_on: [],
        transcript: "/home/user/.claude/projects/-home-user-work-app/#{name}-5b1c2e7a.jsonl",
        subagents: [],
        background: @none,
        tool: nil,
        last_event_at: @now - 600_000,
        partial: false
      },
      fields
    )
  end

  defp tree do
    subagent = fn id, type, tool ->
      %{
        agent_id: id,
        type: type,
        description: "Find the #{type} uses",
        state: :open,
        status: nil,
        tokens: 12_400,
        tool: tool,
        not_read: nil,
        partial: false
      }
    end

    grep = %{name: "Grep", id: "toolu_01", started_at: @now - 2_000}

    agents = [
      agent("main", %{kind: "main", parent: nil, state: "working", background: @none}),
      agent("app-fix", %{
        state: "working",
        tool: %{name: "Bash", id: "toolu_02", started_at: @now - 3_000},
        last_event_at: @now - 3_000,
        background: %{count: 1, since: @now - 120_000, source: "stream", groups: nil}
      }),
      agent("app-docs", %{
        account: "spare",
        state: "working",
        tool: %{name: "Agent", id: "toolu_03", started_at: @now - 90_000},
        subagents: [subagent.("a1", "Explore", grep), subagent.("a2", "Explore", nil)]
      }),
      agent("app-ui", %{
        state: "waiting",
        waits_on: [%{request: "req-1", tool: "Bash", input: %{"command" => "rm -r tmp"}}]
      }),
      agent("app-api", %{account: "third"}),
      agent("app-db", %{account: "third", state: "starting", background: {:unknown, :starting}})
    ]

    sources =
      for account <- ~w(work spare third),
          kind <- ~w(registry stream transcripts sessions),
          into: %{},
          do: {"#{kind}:laptop:#{account}", 140}

    %{agents: agents, sources: Map.put(sources, "registry:laptop:third", 90_000), problems: []}
  end

  test "each agent keeps what is set, times as ages, and only the stale sources" do
    view = AgentView.tree(tree(), @now)

    assert [main, fix, docs, ui, api, db] = view.agents

    assert main == %{
             name: "main",
             kind: "main",
             project: "app",
             parent: nil,
             account: "work",
             state: "working",
             last: "10m"
           }

    assert %{tool: "Bash 3s", last: "3s", bg: %{count: 1, since: "2m"}} = fix
    assert [%{agent_id: "a1", tool: "Grep 2s"} = one, two] = docs.subagents
    assert one == Map.merge(two, %{agent_id: "a1", tool: "Grep 2s"})
    refute Map.has_key?(two, :tool)
    assert [%{request: "req-1"}] = ui.waits_on
    assert Enum.sort(Map.keys(api) -- [:last]) == ~w(account kind name parent project state)a
    # A background the state already explains is not repeated.
    refute Map.has_key?(db, :bg)
    assert view.stale == %{"registry:laptop:third" => "1m"}

    for a <- view.agents, do: refute(Map.has_key?(a, :transcript) or Map.has_key?(a, :partial))
  end

  test "a source owing rows is stale at once, whatever its age (F-766)" do
    owing = Map.merge(tree(), %{owing: ["sessions:laptop", "registry:laptop:third"]})
    filter = %{name: nil, parent: nil, project: nil, state: nil, limit: 25, after: nil}
    want = %{"sessions:laptop" => "owes rows", "registry:laptop:third" => "1m"}

    assert AgentView.tree(owing, @now).stale == want
    assert AgentView.page(owing, filter, @now).stale == want
    assert {:ok, %{stale: ^want}} = AgentView.detail(owing, "app-docs", @now)
  end

  test "an ended subagent shows the age of its end; a running one has none (F-594)" do
    sub = %{agent_id: "a1", type: "Explore", state: :ended, status: "completed", ended_at: nil}
    done = %{sub | ended_at: @now - 40_000}
    running = %{sub | agent_id: "a2", state: :background, status: nil}
    tree = %{agents: [agent("app-docs", %{subagents: [done, running]})], sources: %{}}

    assert %{agents: [%{subagents: [one, two]}]} = AgentView.tree(tree, @now)
    assert %{agent_id: "a1", state: :ended, ended: "40s"} = one
    assert %{agent_id: "a2", state: :background} = two
    refute Map.has_key?(two, :ended)
  end

  test "the agent's view is under half the panel's map, as JSON" do
    full = JSON.encode!(MCP.json({:ok, tree()}))
    slim = JSON.encode!(MCP.json({:ok, AgentView.tree(tree(), @now)}))

    if System.get_env("CAF_F436_SIZES"),
      do: IO.puts("agents (F-428's sample): before #{byte_size(full)}, now #{byte_size(slim)}")

    assert byte_size(slim) * 2 < byte_size(full)
  end

  test "an unread source, a partial read and a reason no state gives are kept" do
    tree = %{
      agents: [agent("app-fix", %{partial: true, background: {:unknown, :no_stream}})],
      sources: %{"stream:laptop:work" => :unread},
      problems: [%{key: 9, problem: :shape}]
    }

    assert %{agents: [a], stale: %{"stream:laptop:work" => "unread"}, problems: [_]} =
             AgentView.tree(tree, @now)

    assert %{partial: true, bg: {:unknown, :no_stream}} = a
  end

  # F-427b: Claude Code's name for the session shows only when it is not the agent's name.
  test "the session's name shows only when it differs from the agent's" do
    tree = %{
      agents: [
        agent("app-fix", %{session_name: "app-fix"}),
        agent("main", %{kind: "main", parent: nil, session_name: "App - shop 2"})
      ]
    }

    assert %{agents: [same, other]} = AgentView.tree(tree, @now)
    refute Map.has_key?(same, :session_name)
    assert other.session_name == "App - shop 2"
  end

  # F-489: the `agents` tool's default answer.
  @all %{name: nil, parent: nil, project: nil, state: nil, limit: 100, after: nil}

  test "a line names who the agent is, where it sits, its state, then only what is set" do
    lines = AgentView.page(tree(), @all, @now).agents

    assert lines == [
             "app-api delegate idle parent=main project=app account=third last=10m",
             "app-db delegate starting parent=main project=app account=third last=10m",
             "app-docs delegate working parent=main project=app account=spare tool=Agent(1m) last=10m",
             "app-fix delegate working parent=main project=app account=work tool=Bash(3s) last=3s",
             "app-ui delegate waiting parent=main project=app account=work waits_on=1 last=10m",
             "main main working project=app account=work last=10m"
           ]

    dialog = %{id: "dialog:app-x:trust", kind: "trust", text: "Trust?", options: ["Yes"]}

    assert AgentView.line(
             agent("app-x", %{state: "dialog", dialog: dialog, last_event_at: nil}),
             @now
           ) ==
             "app-x delegate dialog parent=main project=app account=work dialog=dialog:app-x:trust"

    assert AgentView.line(
             agent("app-y", %{dialog: {:refused, :no_prompts}, last_event_at: nil}),
             @now
           ) ==
             "app-y delegate idle parent=main project=app account=work dialog=refused:no_prompts"

    # F-893: the error's kind, the try of how many, and since when.
    retry = %{since: @now - 180_000, attempt: 4, max: 10, error: "overloaded", status: 529}
    retrying = agent("app-r", %{state: "working", retrying: retry, last_event_at: nil})

    assert AgentView.line(retrying, @now) ==
             "app-r delegate working parent=main project=app account=work retrying=overloaded(4/10,3m)"

    bare = %{since: nil, attempt: nil, max: nil, error: "unknown", status: nil}
    assert AgentView.line(%{retrying | retrying: bare}, @now) =~ ~r/ retrying=unknown\(\?\/\?\)$/
    assert AgentView.retrying(bare, @now) == %{error: "unknown"}

    # F-893: how many servers and plugins failed to load; which ones is in the detail.
    errors = [%{kind: "mcp", name: "tools", reason: "failed"}]
    without = agent("app-e", %{start_errors: errors, last_event_at: nil})
    assert AgentView.line(without, @now) =~ ~r/ start_errors=1$/
    refute AgentView.line(%{without | start_errors: []}, @now) =~ "start_errors"
    assert {:ok, %{agents: [shown]}} = AgentView.detail(%{agents: [without]}, "app-e", @now)
    assert shown.start_errors == errors

    # F-978: its stored row can't be read.
    bad = agent("app-b", %{row_unreadable: true, last_event_at: nil})
    assert AgentView.line(bad, @now) =~ ~r/ row_unreadable=true$/
    refute AgentView.line(%{bad | row_unreadable: false}, @now) =~ "row_unreadable"

    assert {:ok, %{agents: [%{row_unreadable: true}]}} =
             AgentView.detail(%{agents: [bad]}, "app-b", @now)

    # F-974: how often the event log lost its end, and that it can't be read now.
    cuts = %{count: 1, offset: 812, open: true}
    cut = agent("app-c", %{log_cuts: cuts, last_event_at: nil})
    assert AgentView.line(cut, @now) =~ ~r/ log_cuts=1\(open\)$/
    assert AgentView.line(%{cut | log_cuts: %{cuts | open: false}}, @now) =~ ~r/ log_cuts=1$/
    refute AgentView.line(%{cut | log_cuts: nil}, @now) =~ "log_cuts"
    assert {:ok, %{agents: [shown]}} = AgentView.detail(%{agents: [cut]}, "app-c", @now)
    assert shown.log_cuts == cuts

    timeout = agent("app-z", %{dialog: {:unknown, {:timeout, 5_000}}, last_event_at: nil})
    assert AgentView.line(timeout, @now) =~ ~r/ dialog=unknown:timeout$/
  end

  test "each filter keeps only its agents, and a name ending in * is a prefix" do
    names = fn filter ->
      for line <- AgentView.page(tree(), Map.merge(@all, filter), @now).agents,
          do: hd(String.split(line, " "))
    end

    assert names.(%{name: {:exact, "app-fix"}}) == ["app-fix"]
    assert names.(%{name: {:exact, "app-"}}) == []
    assert names.(%{name: {:prefix, "app-d"}}) == ["app-db", "app-docs"]
    assert names.(%{name: {:prefix, ""}}) == names.(%{})
    assert names.(%{parent: "main"}) == ~w(app-api app-db app-docs app-fix app-ui)
    assert names.(%{state: "working"}) == ~w(app-docs app-fix main)
    assert names.(%{project: "lib"}) == []
    assert names.(%{project: "app", state: "working", parent: "main"}) == ~w(app-docs app-fix)
  end

  test "the cursor pages through every agent once, with no doubles or gaps" do
    tree = %{agents: for(i <- Enum.shuffle(1..23), do: agent("app-#{i}", %{}))}

    pages =
      Stream.unfold(nil, fn
        :done ->
          nil

        after_name ->
          page = AgentView.page(tree, %{@all | limit: 5, after: after_name}, @now)
          {page.agents, Map.get(page, :next, :done)}
      end)
      |> Enum.to_list()

    assert Enum.map(pages, &length/1) == [5, 5, 5, 5, 3]
    names = for line <- List.flatten(pages), do: hd(String.split(line, " "))
    assert names == Enum.sort(for a <- tree.agents, do: a.name)

    # A page ends exactly at the last agent: no `next` and no empty page after it.
    refute Map.has_key?(AgentView.page(tree, %{@all | limit: 23}, @now), :next)
  end

  test "a tree that changes between pages still shows each agent there throughout once" do
    names = fn page -> for line <- page.agents, do: hd(String.split(line, " ")) end
    tree = %{agents: for(i <- 10..29, do: agent("app-#{i}", %{}))}

    first = AgentView.page(tree, %{@all | limit: 5}, @now)
    assert names.(first) == ~w(app-10 app-11 app-12 app-13 app-14) and first.next == "app-14"

    # Before the next page: the cursor's own agent and the one after it end, and agents are
    # added before the cursor, at it and after it.
    gone = ~w(app-14 app-15)
    added = ~w(app-00 app-140 app-155 app-99)

    tree = %{
      agents: Enum.reject(tree.agents, &(&1.name in gone)) ++ Enum.map(added, &agent(&1, %{}))
    }

    rest =
      Stream.unfold(first.next, fn
        :done ->
          nil

        cursor ->
          page = AgentView.page(tree, %{@all | limit: 5, after: cursor}, @now)
          {names.(page), Map.get(page, :next, :done)}
      end)
      |> Enum.concat()

    shown = names.(first) ++ rest
    assert shown == Enum.uniq(shown)
    # Every agent there on both reads shows; one added before the cursor waits for a new read.
    stayed = for i <- 10..29, name = "app-#{i}", name not in gone, do: name
    assert stayed -- shown == []
    assert ~w(app-140 app-155 app-99) -- rest == []
    refute "app-00" in shown
  end

  test "a page never splits the agents of one name, which two hosts may share" do
    tree = %{
      agents: [
        agent("app-a", %{}),
        agent("app-b", %{project: "one"}),
        agent("app-b", %{project: "two"}),
        agent("app-c", %{})
      ]
    }

    # Both app-b lines would pass the limit of 2, so the page ends before them.
    assert %{agents: ["app-a " <> _], next: "app-a"} =
             AgentView.page(tree, %{@all | limit: 2}, @now)

    # A page takes its first name whole, even past its limit, so it is never empty.
    assert %{agents: ["app-b " <> _, "app-b " <> _], next: "app-b"} =
             AgentView.page(tree, %{@all | limit: 1, after: "app-a"}, @now)

    assert %{agents: ["app-c " <> _]} =
             AgentView.page(tree, %{@all | limit: 1, after: "app-b"}, @now)
  end

  test "every value of a line is cut, and a page ends at its byte budget" do
    long = String.duplicate("x", 1_000)

    row =
      agent(long, %{
        kind: long,
        state: long,
        parent: long,
        project: long,
        account: long,
        tool: %{name: long, started_at: @now - 3_000},
        dialog: %{id: long}
      })

    line = AgentView.line(row, @now)
    words = String.split(line, " ")
    assert length(words) == 9

    assert Enum.all?(
             Enum.take(words, 3),
             &(String.length(&1) == 64 and String.ends_with?(&1, "…"))
           )

    assert "parent=" <> parent = Enum.at(words, 3)
    assert String.length(parent) == 64
    assert "account=" <> account = Enum.at(words, 5)
    assert String.length(account) == 64 and String.ends_with?(account, "…")
    assert "dialog=" <> dialog = Enum.at(words, 6)
    assert String.length(dialog) == 60 and String.ends_with?(dialog, "…")
    assert "tool=" <> tool = Enum.at(words, 7)
    assert String.length(tool) == 40 and String.ends_with?(tool, "…")

    tree = %{agents: for(i <- 1..100, do: %{row | name: "#{i}-" <> long})}
    page = AgentView.page(tree, @all, @now)
    bytes = byte_size(JSON.encode!(MCP.json({:ok, page})))
    assert length(page.agents) < 100 and is_binary(page.next)
    # The lines stay within the budget; `next` is the whole name, the cursor that pages on.
    assert bytes - byte_size(page.next) < 20_100

    if System.get_env("CAF_F489_SIZES"),
      do:
        IO.puts(
          "agents, lines of 1,000-character values: #{length(page.agents)} lines, #{bytes} bytes"
        )
  end

  test "detail answers one agent as the F-436 view shows it" do
    assert {:ok, %{agents: [docs], stale: stale}} = AgentView.detail(tree(), "app-docs", @now)
    assert [%{agent_id: "a1", tool: "Grep 2s"}, %{agent_id: "a2"}] = docs.subagents
    assert %{account: "spare", tool: "Agent 1m"} = docs
    assert stale == %{"registry:laptop:third" => "1m"}
    assert AgentView.detail(tree(), "app-no", @now) == {:unknown, {:not_in_tree, "app-no"}}
  end

  # The tree an operator's analysis saw outgrow the limit (F-489): 200 agents, each with open
  # background commands and subagents, waits, a tool and a long session name.
  test "a 200-agent tree answers each page well under Claude Code's tool-output limit" do
    busy = fn i ->
      open =
        for j <- 1..6,
            do: %{
              id: "b#{j}",
              summary: String.duplicate("mix test ", 20),
              started_at: @now - 9_000,
              until: nil
            }

      agent("project-#{rem(i, 7)}-unit-#{String.pad_leading("#{i}", 3, "0")}-long-topic", %{
        project: "project-#{rem(i, 7)}",
        parent: "project-#{rem(i, 7)}-main",
        state: "waiting",
        session_name: String.duplicate("A session title ", 4),
        waits_on: [
          %{request: "req-#{i}", tool: "Bash", input: %{"command" => String.duplicate("x", 300)}}
        ],
        tool: %{name: "mcp__caf__service_wait", id: "toolu_#{i}", started_at: @now - 3_000_000},
        last_event_at: @now - 3_000_000,
        background_open: open,
        subagents_open: open,
        background: %{count: 6, since: @now - 9_000, source: "stream", groups: 2}
      })
    end

    tree = %{agents: Enum.map(1..200, busy), sources: %{}, problems: []}
    size = &byte_size(JSON.encode!(MCP.json({:ok, &1})))

    # A page of 100, the most, then the cursor's next page: the whole tree in two answers.
    first = AgentView.page(tree, @all, @now)
    second = AgentView.page(tree, %{@all | after: first.next}, @now)
    assert length(first.agents) == 100 and length(second.agents) == 100
    refute Map.has_key?(second, :next)

    if System.get_env("CAF_F489_SIZES"),
      do:
        IO.puts(
          "agents, 200 busy agents: F-436 view #{size.(AgentView.tree(tree, @now))}, " <>
            "first page #{size.(first)}, second page #{size.(second)}"
        )

    # A token holds at least one character, so 25,000 characters stay under Claude Code's
    # default limit of 25,000 tokens for an MCP answer (docs/build-notes/F-489.md).
    assert size.(first) < 25_000 and size.(second) < 25_000
  end

  # F-587: a busy host's tree, 300 agents on six projects and three accounts, a third of them
  # ended and some held by a usage limit. `docs/build-notes/F-587.md` measures this fixture.
  defp many do
    for i <- 1..300 do
      project = "project-#{rem(i, 6)}"
      held = %{why: "its session's usage limit until 2026-12-11T21:00:00Z", since: @now - 600_000}

      agent("#{project}-#{project}-u-#{String.pad_leading("#{i}", 3, "0")}-a-topic-of-words", %{
        project: project,
        parent: "#{project}-main",
        account: Enum.at(~w(primary second third), rem(i, 3)),
        state: if(i > 200, do: "ended", else: Enum.at(~w(idle working), rem(i, 2))),
        tool: if(rem(i, 4) == 2, do: %{name: "Bash", started_at: @now - 60_000}),
        held: if(rem(i, 4) == 0, do: held)
      })
    end
  end

  test "the default page of a many-agent tree is short and counts what it leaves out" do
    tree = %{agents: many(), sources: %{}, problems: []}
    size = &byte_size(JSON.encode!(MCP.json({:ok, &1})))
    default = Map.merge(@all, %{limit: 25, all: false})

    page = AgentView.page(tree, default, @now)
    assert length(page.agents) == 25
    # 200 agents have not ended: 25 shown, 175 left; the 100 that ended are counted only.
    assert %{left: 175, ended: 100} = page
    refute Enum.any?(page.agents, &(&1 =~ " ended "))
    assert hd(page.agents) =~ ~r/ account=(primary|second|third) /
    assert Enum.any?(page.agents, &(&1 =~ " · message waiting 10m: its session's usage limit"))

    # The last page has no `next` and no `left`; `ended` shows on every page.
    last = AgentView.page(tree, %{default | after: "project-5-project-5-u-1"}, @now)
    assert length(last.agents) == 17
    refute Map.has_key?(last, :next) or Map.has_key?(last, :left)
    assert last.ended == 100

    # `all` shows the ended agents and counts none; a filter counts only its own.
    assert %{left: 275} = everything = AgentView.page(tree, %{default | all: true}, @now)
    refute Map.has_key?(everything, :ended)
    assert %{ended: 17} = AgentView.page(tree, %{default | project: "project-0"}, @now)

    if System.get_env("CAF_F587_SIZES"),
      do: IO.puts("agents, 300-agent tree, default page: #{size.(page)} bytes")

    assert size.(page) < 5_000
  end

  # F-443: what a session waits on between its messages, as ages and a time left.
  test "open background commands and subagents show with their ages and their until" do
    bg = [
      %{id: "b1", summary: "mix test", started_at: @now - 120_000, until: @now + 240_000},
      %{id: "b2", summary: "tail -f log", started_at: @now - 5_000, until: nil},
      %{id: "b3", summary: "gh run watch", started_at: @now - 600_000, until: @now - 120_000}
    ]

    sub = [%{id: "g1", description: "Look", started_at: @now - 60_000, until: nil}]
    tree = %{agents: [agent("main", %{background_open: bg, subagents_open: sub})]}

    assert %{agents: [a]} = AgentView.tree(tree, @now)

    assert a.bg_open == [
             %{id: "b1", summary: "mix test", since: "2m", until: "in 4m"},
             %{id: "b2", summary: "tail -f log", since: "5s"},
             %{id: "b3", summary: "gh run watch", since: "10m", until: "over 2m"}
           ]

    assert a.subagents_open == [%{id: "g1", description: "Look", since: "1m"}]

    # Nothing open shows nothing.
    assert %{agents: [quiet]} = AgentView.tree(%{agents: [agent("app-fix", %{})]}, @now)
    refute Map.has_key?(quiet, :bg_open) or Map.has_key?(quiet, :subagents_open)
  end

  # F-888: what the framework waits for in the agent's place.
  test "held waits show as a count on the line, and each with its ages in the detail" do
    wait = %{id: 7, on: %{"run" => "run-7"}, note: "land"}
    wait = Map.merge(wait, %{asked_at: @now - 120_000, until: @now + 240_000})
    late = %{wait | id: 8, note: nil, until: @now - 5_000}
    row = agent("main", %{held_waits: [wait, late]})
    assert %{agents: [a]} = AgentView.tree(%{agents: [row]}, @now)

    assert a.held_waits == [
             %{id: 7, on: %{"run" => "run-7"}, note: "land", since: "2m", until: "in 4m"},
             %{id: 8, on: %{"run" => "run-7"}, since: "2m", until: "over 5s"}
           ]

    assert AgentView.line(row, @now) =~ " held_waits=2"
    quiet = agent("main", %{held_waits: []})
    refute AgentView.line(quiet, @now) =~ "held_waits"
    assert %{agents: [shown]} = AgentView.tree(%{agents: [quiet]}, @now)
    refute Map.has_key?(shown, :held_waits)
  end
end
