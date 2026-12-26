defmodule CodingAgentFramework.PromptsRestartsTest do
  # F-958 (`HostDown.tla`): the prompt of a host that is down, read from a real `Watch`. The test is
  # what starts a host, and every other owner: no other prompt is open, so none is asked.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Intake, Mailbox, Prompts, Sessions, Watch}

  setup do
    db = Path.join(test_dir(), "caf.db")
    {:ok, _} = Intake.Table.open(db)
    {:ok, _} = Sessions.Agents.open(db, "test")
    {:ok, _} = Mailbox.Table.open(db)
    acts = start_supervised!({Acts, db: db, start_id: "s1", host: "test", instance: "t"})
    watch = start_supervised!({Watch, db: db, remedies: Watch.default_remedies()})
    %{db: db, acts: acts, watch: watch}
  end

  defp opts(c) do
    me = self()
    paths = for key <- ~w(intake_db sessions_db mailbox_db watch_db acts_db)a, do: {key, c.db}
    owners = [host: "test", intake: me, sessions: me, mailbox: me, watch: c.watch, acts: c.acts]
    owners ++ paths ++ [notify: &send(me, {:prompts, &1})]
  end

  # `answer` is what the start of the host says.
  defp inbox(c, answer) do
    me = self()

    restart = fn host, at, who ->
      send(me, {:start, host, at, who})
      answer
    end

    start_supervised!({Prompts, opts(c) ++ [restart: restart]})
  end

  defp down(c, host, at) do
    symptom = %{
      kind: "host_down",
      target: "host:#{host}",
      state: "host_down:#{host}:#{at}",
      source: "stuck_links",
      since: at,
      evidence: %{host: host, last: "link, :sqlite"}
    }

    {:ok, _} = Watch.record(c.watch, symptom)
  end

  defp pass(c), do: Watch.pass(c.watch, {"stuck_links", "host_down"}, %{targets: [], states: []})

  test "a host that went down while no inbox ran is asked for once, also over a restart", c do
    down(c, "mac", 5)
    prompts = inbox(c, {:ok, :running})
    assert_receive {:prompts, %{ids: ["restarts:mac:5"]}}, scaled(5_000)

    assert {:ok, [%{kind: "restarts", options: ["start"], opened_at: 5, status: "open"} = p]} =
             Prompts.read(prompts)

    assert {p.agent, p.deadline} == {nil, nil}
    assert p.text =~ "host mac is down" and p.text =~ "(last: link, :sqlite)"

    :ok = stop_supervised(Prompts)
    prompts = inbox(c, {:ok, :running})
    assert {:ok, [%{id: "restarts:mac:5"}]} = Prompts.read(prompts)
    assert {:ok, [_]} = Acts.rows(c.acts, act: "opened")
  end

  test "its answer starts that end of that host, and nothing else does", c do
    # A host's name may hold a colon.
    down(c, "mac:2", 5)
    prompts = inbox(c, {:ok, :running})
    id = "restarts:mac:2:5"

    assert Prompts.answer(prompts, id, "stop", "sam") == {:refused, {:bad, :choice}}
    assert Prompts.answer(prompts, "restarts:mac:2:4", "start", "sam") == {:refused, :no_prompt}
    refute_received {:start, _, _, _}

    assert Prompts.answer(prompts, id, "start", "sam") == {:ok, :running}
    assert_received {:start, "mac:2", 5, "sam"}

    pass(c)
    assert Prompts.answer(prompts, id, "start", "sam") == {:refused, :settled}
    refute_received {:start, _, _, _}
    assert {:ok, []} = Prompts.read(prompts)
  end

  for state <- [:starting, :running, {:ended, {:link, :sqlite}, 9}] do
    test "a host at #{inspect(state)} refuses by that name, and the prompt stays", c do
      down(c, "mac", 5)
      no = {:refused, unquote(Macro.escape(state))}
      prompts = inbox(c, no)
      assert Prompts.answer(prompts, "restarts:mac:5", "start", "sam") == no
      assert {:ok, [%{id: "restarts:mac:5", status: "open"}]} = Prompts.read(prompts)

      pass(c)
      assert {:ok, []} = Prompts.read(prompts)
    end
  end

  # The config names no node any more, and a row of an older one is still open.
  test "with nothing that starts a host there is no such prompt", c do
    down(c, "mac", 5)
    prompts = start_supervised!({Prompts, opts(c)})
    assert {:ok, []} = Prompts.read(prompts)

    given = opts(c) |> Keyword.take(~w(host intake)a)
    paths = for key <- ~w(intake_db sessions_db mailbox_db watch_db acts_db)a, do: {key, c.db}
    given = [prompts: prompts] ++ given ++ paths
    none = start_supervised!({Prompts.Reader, given}, id: :none)
    some = [restart: fn _, _, _ -> :ok end] ++ given
    some = start_supervised!({Prompts.Reader, some}, id: :some)
    assert {:ok, []} = Prompts.read(none)
    assert {:ok, [%{id: "restarts:mac:5"}]} = Prompts.read(some)
  end
end
