defmodule CodingAgentFramework.MCP.AgentViewTest do
  # The agent's view of the tree (F-436) on a tree shaped as F-428 sampled one: a main session
  # and five delegates on three accounts of one host, one delegate with two subagents.
  use ExUnit.Case, async: true

  alias CodingAgentFramework.MCP
  alias CodingAgentFramework.MCP.AgentView

  doctest AgentView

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
             "app-api delegate idle parent=main project=app last=10m",
             "app-db delegate starting parent=main project=app last=10m",
             "app-docs delegate working parent=main project=app tool=Agent(1m) last=10m",
             "app-fix delegate working parent=main project=app tool=Bash(3s) last=3s",
             "app-ui delegate waiting parent=main project=app waits_on=1 last=10m",
             "main main working project=app last=10m"
           ]

    dialog = %{id: "dialog:app-x:trust", kind: "trust", text: "Trust?", options: ["Yes"]}

    assert AgentView.line(
             agent("app-x", %{state: "dialog", dialog: dialog, last_event_at: nil}),
             @now
           ) ==
             "app-x delegate dialog parent=main project=app dialog=dialog:app-x:trust"

    assert AgentView.line(
             agent("app-y", %{dialog: {:refused, :no_prompts}, last_event_at: nil}),
             @now
           ) ==
             "app-y delegate idle parent=main project=app dialog=refused:no_prompts"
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

    # The default page, then the cursor's next page: the whole tree in two answers.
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
end
