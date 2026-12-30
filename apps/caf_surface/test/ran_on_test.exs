defmodule CodingAgentFramework.RanOnTest do
  # F-1066: at its start the tree hands `Sessions` the accounts of each conversation that an
  # earlier build moved, from what its other parts stored. The whole tree under this test's own
  # home, tmux server and ports.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Config, HeadlessStandIn, Store, Tmux, Transcripts}
  alias CodingAgentFramework.Sessions.Table

  setup do
    dir = test_dir()
    home = Path.join(dir, "home")

    {:ok, config} =
      Config.new(
        home: home,
        instance: instance_name("ran-on"),
        programs: programs().paths,
        accounts: ["work", "other"],
        projects: %{},
        mains: %{},
        ports: %{intake: free_port(), mcp: free_port()},
        claude: HeadlessStandIn.write!(dir, :on_message),
        env: %{home: dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"},
        user: user(),
        interval: 200,
        undeclared_cues: :raise,
        pressure: calm_pressure(dir)
      )

    File.mkdir_p!(home)
    {:ok, server} = CodingAgentFramework.server(config)
    on_exit(fn -> Tmux.kill_server(server) end)
    on_exit(fn -> end_recorded(dir) end)
    db = Path.join(home, "caf.db")
    {:ok, table} = Table.open(db)
    %{config: config, db: db, table: table}
  end

  test "a moved conversation's accounts come from its transcripts, else its copies", ctx do
    host = ctx.config.workstation
    {:ok, transcripts} = Transcripts.Table.open(ctx.db)
    {:ok, acts} = CodingAgentFramework.Acts.Table.open(ctx.db)

    for name <- ~w(read copied stayed) do
      row = %{host: host, name: name, socket: name, role: "delegate", cwd: ctx.config.home}
      row = Map.merge(row, %{account: "work", session_id: "s-" <> name, parent: "m"})
      Table.update(ctx.table, Table.starting(ctx.table, row), status: "stopped")
    end

    for {session, account} <- [{"s-read", "other"}, {"s-read", "work"}, {"s-stayed", "work"}] do
      Store.insert(transcripts, "transcripts_sessions",
        host: host,
        account: account,
        session_id: session,
        path: "/none/#{session}.jsonl",
        fold: :erlang.term_to_binary(Transcripts.Fold.new()),
        rewrites: 0,
        written_at: 1
      )
    end

    # A copy that failed moved nothing.
    for {name, outcome} <- [{"copied", "verified"}, {"stayed", "failed"}] do
      Store.insert(acts, "acts",
        actor: "mains",
        target: "agent:" <> name,
        act: "copy",
        start_id: "s0",
        status: "settled",
        outcome: outcome,
        detail: JSON.encode!(%{from: "other", to: "work", session_id: "s-" <> name}),
        claimed_at: 1,
        ended_at: 1
      )
    end

    both = ~s(["other","work"])

    # The second start changes nothing.
    for id <- [:first, :second] do
      start_supervised!(Supervisor.child_spec({CodingAgentFramework, ctx.config}, id: id))
      read = fn -> for n <- ~w(read copied stayed), do: Table.get(ctx.table, host, n).ran_on end

      filled = fn -> if read.() == [both, both, nil], do: {:ok, :filled}, else: read.() end
      assert {:ok, :filled} = await(filled, scaled(20_000))
      stop_supervised!(id)
      assert read.() == [both, both, nil]
    end
  end
end
