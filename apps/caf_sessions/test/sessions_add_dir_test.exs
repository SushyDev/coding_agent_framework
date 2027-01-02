defmodule CodingAgentFramework.SessionsAddDirTest do
  @moduledoc """
  The trust mark of a start's due directory while another writer holds the lock of the account's
  `.claude.json`, and Claude Code's question about a directory that stays unmarked, "Adding a
  new directory:" (F-1097; `Trust.tla` and `Dialog.tla`'s `AddedTwice`). Over a real `Sessions`,
  `Inlet`, `Registry`, git, dtach and tmux in this test's own directory, with the screen
  stand-in for Claude Code 2.1.354.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog, only: [capture_log: 1]

  alias CodingAgentFramework.{Acts, Holder, Inlet, Registry, ScreenStandIn}
  alias CodingAgentFramework.{Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.{Agents, Table}

  @press 60_000
  @yes "Yes, add it"
  @exit "No, exit"
  # A lock held for every try, and one a test lets go long before the last.
  @subject_tries {2, 20}
  @many {600, 50}
  @marked %{"hasTrustDialogAccepted" => true}

  setup {SessionsSetup, :sessions}

  setup ctx do
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    # One `Sessions` settles these rows, each test's own.
    :ok = stop_supervised(Sessions)
    File.write!(state_file(ctx), ~s({"numStartups":3}))
    {:ok, agents} = Agents.open(Path.join(ctx.dir, "caf.db"), "test")

    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.354", stand_in_idle(), dialogs: [:add_dir], marks: true)

    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    {:ok, launch: launch, agents: agents, opts: ctx.opts ++ [inlet: inlet, look: 50]}
  end

  # Trust.tla's CAgain: the first try meets the lock held, and a later one, once it is free,
  # writes the mark, so no question is drawn. The tries are the start's own: `Sessions` answers
  # another caller while they go on.
  test "a lock held at the first try, then free, draws no question", ctx do
    sessions = sessions(ctx, mark_again: @many)
    File.mkdir!(lock(ctx))
    start = start_task(ctx, sessions, "a1", ctx.launch)
    assert {:ok, _} = await(fn -> with %{} = row <- row(ctx, "a1"), do: {:ok, row} end)

    assert {:ok, []} = Sessions.ends_owed(sessions)
    assert %{status: "starting", worktree: nil} = row(ctx, "a1")
    assert ScreenStandIn.argvs(ctx.dir) == []
    refute marked?(ctx, due(ctx, "a1"))

    File.rmdir!(lock(ctx))
    assert {:ok, _} = Task.await(start, scaled(60_000))
    assert %{status: "running", worktree: nil} = row(ctx, "a1")
    assert marked?(ctx, due(ctx, "a1"))
    assert ScreenStandIn.added(ctx.dir) == [] and ScreenStandIn.dialog_keys(ctx.dir) == []
  end

  # The worktree's mark takes the same tries: the lock is let go once the tree's setup has run,
  # and both directories are marked before the hold.
  test "a worktree's mark is tried again too", ctx do
    sessions = sessions(ctx, mark_again: @many)
    File.mkdir!(lock(ctx))
    set_up = Path.join(ctx.dir, "set-up")

    start =
      start_task(
        ctx,
        sessions,
        "a2",
        tree(ctx, [[program!(:sh), "-c", ~S(: > "$1"), "sh", set_up]])
      )

    assert {:ok, _} = await(fn -> if File.exists?(set_up), do: {:ok, set_up} end)
    File.rmdir!(lock(ctx))

    assert {:ok, _} = Task.await(start, scaled(60_000))
    assert %{status: "running", worktree: "added; trusted", cwd: cwd} = row(ctx, "a2")
    assert marked?(ctx, cwd) and marked?(ctx, due(ctx, "a2"))
    assert ScreenStandIn.added(ctx.dir) == []
  end

  # The lock held for every try: nothing is written, the log says so once, and the question
  # waits on a person, in a folder the operator's rule names too (OnlyAsked, `AddDirByRule`).
  # Its Yes goes on and sends the brief.
  test "a lock held for every try leaves the question to a person, whose Yes sends the brief",
       ctx do
    acts = acts(ctx)
    sessions = sessions(ctx, mark_again: @subject_tries, acts: acts)
    File.mkdir!(lock(ctx))
    due = due(ctx, "a3")
    launch = Keyword.put(ctx.launch, :trusted, :checkout)

    log =
      capture_log(fn ->
        assert {:unknown, {:dialog, :add_dir}} =
                 Sessions.start(sessions, "a3", ctx.account, launch)
      end)

    assert [_, _] = String.split(log, "#{due} was not marked trusted: {:refused, :locked}")
    refute marked?(ctx, due)
    assert File.dir?(lock(ctx))

    assert %{status: "dialog", trust: "checkout"} = row = Agents.get(ctx.agents, "a3")

    assert %{kind: :add_dir, paths: [^due], options: [@exit, @yes], at: at, answers: %{}} =
             Agents.dialog(row)

    assert ScreenStandIn.dialog_keys(ctx.dir) == [] and ScreenStandIn.prompts(ctx.dir) == []
    assert {:ok, []} = Acts.rows(acts, act: "answer_startup")

    assert {:ok, :sent} =
             Sessions.answer_dialog(sessions, "a3", "add_dir", @yes, at: at, press: @press)

    assert {:ok, _} = running(ctx, sessions, "a3")
    assert ScreenStandIn.added(ctx.dir) == [{"yes", due}]
    assert {:ok, ["brief"]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
  end

  # Claude Code 2.1.358's No ends a start that carries a prompt, as the trust dialog's does: the
  # row is stopped and its name is free.
  test "a No ends a start that carries a brief", ctx do
    sessions = at_question(ctx, "a4", ctx.launch)

    assert {:ok, :sent} =
             Sessions.answer_dialog(sessions, "a4", :add_dir, @exit, press: @press)

    assert {:ok, row} =
             await(fn -> with %{status: "stopped"} = r <- row(ctx, "a4"), do: {:ok, r} end)

    assert Agents.free?(row)
    assert ScreenStandIn.added(ctx.dir) == [{"no", due(ctx, "a4")}]
    assert ScreenStandIn.prompts(ctx.dir) == []
  end

  # With no prompt its No is another option, and the start goes on without the directory.
  test "a No of a start with no brief goes on without the directory", ctx do
    no = "No, start without it"
    sessions = at_question(ctx, "a5", Keyword.delete(ctx.launch, :prompt))
    assert %{options: [^no, @yes]} = Agents.dialog(Agents.get(ctx.agents, "a5"))
    assert {:ok, :sent} = Sessions.answer_dialog(sessions, "a5", :add_dir, no, press: @press)
    assert {:ok, _} = running(ctx, sessions, "a5")
    assert ScreenStandIn.added(ctx.dir) == [{"no", due(ctx, "a5")}]
  end

  # EndEnds and NeverRefused: an end at the question sends SIGTERM to the held program, since
  # its first option is no exit on every start, and presses nothing.
  test "an end at the question ends the start", ctx do
    delegate = Keyword.merge(ctx.launch, kind: :delegate, parent: "m1")
    sessions = at_question(ctx, "a6", delegate)
    assert {:ok, :stopped} = Sessions.stop(sessions, "a6", press: @press)
    assert %{status: "stopped"} = row(ctx, "a6")
    refute match?({:ok, :live}, Holder.state(ctx.holder, "a6"))
    assert ScreenStandIn.dialog_keys(ctx.dir) == [] and ScreenStandIn.added(ctx.dir) == []
  end

  # KeptAcrossRestart: the row keeps the question, its read among it, so its prompt keeps its
  # id, and the answer goes to the new process.
  test "a restart keeps the question, and its Yes then sends the brief", ctx do
    first = at_question(ctx, "a7", ctx.launch)
    asked = Agents.dialog(Agents.get(ctx.agents, "a7"))
    GenServer.stop(first)

    second = sessions(ctx)
    assert {:ok, []} = Sessions.ends_owed(second)
    assert %{status: "dialog"} = row = Agents.get(ctx.agents, "a7")
    assert Agents.dialog(row) == asked

    assert {:ok, :sent} =
             Sessions.answer_dialog(second, "a7", :add_dir, @yes, at: asked.at, press: @press)

    assert {:ok, _} = running(ctx, second, "a7")
    assert {:ok, ["brief"]} = await(fn -> nonempty(ScreenStandIn.prompts(ctx.dir)) end)
  end

  # Dialog.tla's reads: a start given two directories no mark covers asks about each, one after
  # the other. The first's answer is none to the second, and one naming the first's read presses
  # nothing on the second.
  test "each unmarked directory of one start is its own question", ctx do
    other = Path.join(ctx.dir, "other")
    File.mkdir!(other)
    due = due(ctx, "a8")
    sessions = at_question(ctx, "a8", Keyword.put(ctx.launch, :options, %{add_dirs: [other]}))
    assert %{paths: [one], at: first} = Agents.dialog(Agents.get(ctx.agents, "a8"))

    assert {:ok, :sent} =
             Sessions.answer_dialog(sessions, "a8", :add_dir, @yes, at: first, press: @press)

    assert {:ok, %{paths: [two], at: second, answers: answers}} =
             await(fn ->
               with %{at: at} = d when at != first <- Agents.dialog(Agents.get(ctx.agents, "a8")),
                    do: {:ok, d}
             end)

    assert Enum.sort([one, two]) == Enum.sort([other, due])
    assert answers == %{}

    assert {:refused, {:read, ^second}} =
             Sessions.answer_dialog(sessions, "a8", :add_dir, @yes, at: first, press: @press)

    assert {:ok, :sent} =
             Sessions.answer_dialog(sessions, "a8", :add_dir, @yes, at: second, press: @press)

    assert {:ok, _} = running(ctx, sessions, "a8")
    assert ScreenStandIn.added(ctx.dir) == [{"yes", one}, {"yes", two}]
  end

  # A start whose due directory stays unmarked, at its question.
  defp at_question(ctx, name, launch) do
    sessions = sessions(ctx, mark_again: @subject_tries)
    File.mkdir!(lock(ctx))

    capture_log(fn ->
      assert {:unknown, {:dialog, :add_dir}} = Sessions.start(sessions, name, ctx.account, launch)
    end)

    assert %{status: "dialog"} = Agents.get(ctx.agents, name)
    sessions
  end

  defp start_task(ctx, sessions, name, launch) do
    Task.async(fn ->
      Sessions.start(sessions, name, ctx.account, launch, timeout: scaled(60_000))
    end)
  end

  defp sessions(ctx, extra \\ []) do
    opts = Keyword.merge(ctx.opts, extra)

    start_supervised!(
      Supervisor.child_spec({Sessions, opts}, id: make_ref(), restart: :temporary)
    )
  end

  defp acts(ctx) do
    spec = {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"}
    start_supervised!(spec)
  end

  # The session file is read on the Registry's cue, as the app's Cues hands it.
  defp running(ctx, sessions, name) do
    await(fn ->
      {:ok, _} = Registry.read(ctx.registry)
      Sessions.cue(sessions, %{topic: "registry:test:work", ids: []})
      with %{status: "running"} = row <- row(ctx, name), do: {:ok, row}
    end)
  end

  # A launch in a worktree of a repository of this test's own, with the setup `setup`.
  defp tree(ctx, setup) do
    repo = Path.join(ctx.dir, "repo")
    git!(ctx, ["init", "-q", "-b", "main", repo])
    commit = ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty"]
    git!(ctx, ["-C", repo | commit ++ ["-m", "init"]])

    project = %{
      name: "app",
      repo: repo,
      trunk: "main",
      remote: nil,
      setup: setup,
      setup_timeout: scaled(30_000),
      env: %{"HOME" => ctx.dir}
    }

    ctx.launch
    |> Keyword.delete(:cwd)
    |> Keyword.put(:worktree, %{project: project, branch: "unit/a2"})
  end

  # git in an empty environment, on this test's own repository only.
  defp git!(ctx, args) do
    env = ["-i", "HOME=#{ctx.dir}", program!(:git) | args]
    {out, status} = System.cmd(program!(:env), env, stderr_to_stdout: true)
    if status != 0, do: raise("git #{inspect(args)}: #{out}")
  end

  defp nonempty([]), do: nil
  defp nonempty(list), do: {:ok, list}

  defp due(ctx, name), do: Sessions.due_dir(ctx.dir, name)
  defp row(ctx, name), do: Table.get(ctx.table, "test", name)
  defp state_file(ctx), do: Path.join(ctx.account.config_dir, ".claude.json")
  defp lock(ctx), do: state_file(ctx) <> ".lock"

  defp marked?(ctx, dir) do
    state = ctx |> state_file() |> File.read!() |> JSON.decode!()
    state["projects"][dir] == @marked
  end
end
