defmodule CodingAgentFramework.SessionsTrustTest do
  @moduledoc """
  The trust mark a start writes on its account before it runs in a worktree the framework made
  (F-255, `model/tla/Trust.tla`), over a real `Sessions`, `Inlet`, `Registry`, git, dtach and
  tmux in this test's own directory, with the screen stand-in drawing 2.1.322's trust dialog
  unless `.claude.json` marks its folder's real path, as the real program does.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Acts, Inlet, Registry, ScreenStandIn, Sessions}
  alias CodingAgentFramework.SessionsSetup
  alias CodingAgentFramework.Sessions.{Agents, Dialog, Table}

  @trust "Yes, I trust this folder"
  # What Claude Code keeps in `.claude.json` after its first start, in short.
  @state %{"hasCompletedOnboarding" => true, "numStartups" => 3, "projects" => %{"/x" => %{}}}

  setup {SessionsSetup, :sessions}

  setup ctx do
    repo = Path.join(ctx.dir, "repo")
    git!(ctx, ["init", "-q", "-b", "main", repo])

    git!(
      ctx,
      ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q"] ++
        ["--allow-empty", "-m", "init"]
    )

    # The root as git prints it: the test's directory may sit behind a symlink (/tmp on macOS).
    {root, 0} = System.cmd(program!(:sh), ["-c", ~S(cd -- "$1" && pwd -P), "sh", ctx.dir])
    see = scaled(2_000)
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: see})
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), trust: true, marks: true)
    write_state!(ctx.account)
    {:ok, agents} = Agents.open(Path.join(ctx.dir, "caf.db"), "test")

    {:ok,
     repo: repo,
     root: Path.join(String.trim(root), "worktrees"),
     claude: claude,
     agents: agents,
     opts: ctx.opts ++ [inlet: inlet, look: 50]}
  end

  # MarkBeforeStart: the mark is on the account before the hold, so the program shows no
  # dialog and nothing is pressed; Claude Code's own keys stay. A start again finds it there.
  test "a start in a worktree the framework made is trusted first, and never pressed", ctx do
    sessions = sessions(ctx)
    path = Path.join([ctx.root, "app", "t1"])

    assert {:ok, %{pid: pid}} =
             Sessions.start(sessions, "t1", ctx.account, tree_launch(ctx, "unit/t1"))

    assert %{status: "running", cwd: ^path, worktree: "added; trusted"} = row(ctx, "t1")
    assert ScreenStandIn.dialog_keys(ctx.dir) == []
    refute File.exists?(Path.join(ctx.dir, "trusted"))

    state = read_state!(ctx.account)
    assert state["projects"][path] == %{"hasTrustDialogAccepted" => true}

    assert Map.take(state, ["hasCompletedOnboarding", "numStartups"]) ==
             Map.delete(@state, "projects")

    assert state["projects"]["/x"] == %{}
    refute File.exists?(lock(ctx.account))
    # Claude Code writes the file 0600; the mark keeps the file's mode.
    assert File.stat!(state_file(ctx.account)).mode |> Bitwise.band(0o777) == 0o600

    settled!(ctx, pid)
    assert {:ok, :stopped} = Sessions.stop(sessions, "t1", press: @press)
    assert {:ok, _} = Sessions.start(sessions, "t1", ctx.account, tree_launch(ctx, "unit/t1"))
    assert %{worktree: "reused; trusted already"} = row(ctx, "t1")
    assert ScreenStandIn.dialog_keys(ctx.dir) == []
  end

  # Only a tree the framework made: a start in another folder writes no mark and meets the
  # dialog, as before. The operator's rule names no other folder (F-286, `Dialog.tla`'s
  # TrustAny): nothing presses it, and it waits on a person.
  test "a start outside the worktrees gets no mark and meets the trust dialog", ctx do
    acts = acts(ctx)
    sessions = sessions(ctx, acts: acts)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, ctx.claude)

    assert {:unknown, {:dialog, :trust}} = Sessions.start(sessions, "t2", ctx.account, launch)
    # No mark on the folder; only the side panel closed (F-682) and the due directory marked
    # (F-749), as at every interactive start.
    due = Sessions.due_dir(ctx.dir, "t2")

    assert read_state!(ctx.account) ==
             @state
             |> Map.put("diffSidebarOpen", false)
             |> put_in(["projects", due], %{"hasTrustDialogAccepted" => true})

    assert %{status: "dialog", trust: nil} = Agents.get(ctx.agents, "t2")
    assert ScreenStandIn.dialog_keys(ctx.dir) == []
    assert {:ok, []} = Acts.rows(acts, act: "answer_startup")
  end

  # RefusedWroteNothing, and the operator's rule as the fallback (F-286, `Dialog.tla`'s Rule):
  # a lock another writer holds refuses the mark at once, the row says so, and the trust dialog
  # the start then meets is pressed by the framework, no person asked, an act in `Acts` naming
  # the rule and the folder. The start goes on to run.
  test "a mark refused while the lock is held leaves the dialog to the rule's press", ctx do
    acts = acts(ctx)
    sessions = sessions(ctx, acts: acts)
    File.mkdir!(lock(ctx.account))
    path = Path.join([ctx.root, "app", "t3"])

    assert {:ok, _} = Sessions.start(sessions, "t3", ctx.account, tree_launch(ctx, "unit/t3"))

    assert %{status: "running", trust: "worktree", worktree: "added; not trusted: locked"} =
             row(ctx, "t3")

    assert read_state!(ctx.account) == @state
    # The lock is the other writer's: it is left as it was.
    assert File.dir?(lock(ctx.account))
    assert File.exists?(Path.join(ctx.dir, "trusted"))
    assert_rule_act(acts, "t3", "worktree", path)
    assert %{trust: %{label: @trust, mark: "sent"}} = Dialog.answers(row(ctx, "t3"))
  end

  # The rule's other folder (F-286): a main session's checkout the app configured, which its
  # caller names (`Mains` does, `trusted: :checkout`). The framework presses the trust dialog
  # there as in a worktree; the row keeps the rule. A delegate, or a worktree's start, may not
  # name it.
  test "a main session's start in its configured checkout passes the trust dialog", ctx do
    acts = acts(ctx)
    sessions = sessions(ctx, acts: acts)

    launch =
      SessionsSetup.launch(ctx, :at_start)
      |> Keyword.merge(claude: ctx.claude, cwd: ctx.repo, trusted: :checkout)

    assert {:ok, _} = Sessions.start(sessions, "t5", ctx.account, launch)
    assert %{status: "running", trust: "checkout", cwd: cwd} = row(ctx, "t5")
    assert ScreenStandIn.dialog_keys(ctx.dir) == ["down", "enter"]
    assert_rule_act(acts, "t5", "checkout", cwd)

    delegate = Keyword.merge(launch, role: :delegate, kind: :delegate, parent: "t5")
    assert {:refused, {:bad, :trusted}} = Sessions.start(sessions, "t6", ctx.account, delegate)

    tree = Keyword.put(tree_launch(ctx, "unit/t7"), :trusted, :checkout)
    assert {:refused, {:bad, :trusted}} = Sessions.start(sessions, "t7", ctx.account, tree)
    assert row(ctx, "t6") == nil and row(ctx, "t7") == nil
  end

  # The rule covers the imports dialog in the same folders (F-313, `Dialog.tla`'s Rule): a start
  # in a worktree the framework made, marked trusted so no trust dialog shows, meets the imports
  # dialog, and the framework allows the imports with no person: one act, its state the kind.
  test "a start in a worktree the framework made passes the imports dialog by the rule", ctx do
    acts = acts(ctx)
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:imports])
    sessions = sessions(ctx, acts: acts)
    path = Path.join([ctx.root, "app", "t8"])
    launch = Keyword.put(tree_launch(ctx, "unit/t8"), :claude, claude)

    assert {:ok, _} = Sessions.start(sessions, "t8", ctx.account, launch)
    assert %{status: "running", trust: "worktree", worktree: "added; trusted"} = row(ctx, "t8")
    assert File.read!(Path.join(ctx.dir, "imports")) == "yes"
    assert ScreenStandIn.dialog_keys(ctx.dir) == ["down", "enter"]
    assert [act] = assert_rule_acts(acts, "t8", "worktree", path, 1)
    assert act.state =~ "imports"
    answers = Dialog.answers(row(ctx, "t8"))
    assert %{imports: %{label: "Yes, allow external imports", mark: "sent"}} = answers
    refute Map.has_key?(answers, :trust)
  end

  # Anywhere else the imports dialog waits on a person, as before (`Break_Dialog_ImportsAny`).
  test "an imports dialog in a folder the rule does not name waits on a person", ctx do
    acts = acts(ctx)
    claude = ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:imports])
    sessions = sessions(ctx, acts: acts)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)

    assert {:unknown, {:dialog, :imports}} = Sessions.start(sessions, "t9", ctx.account, launch)
    assert %{status: "dialog", trust: nil} = row = Agents.get(ctx.agents, "t9")
    assert %{kind: :imports, answers: answers} = Agents.dialog(row)
    assert answers == %{}
    assert ScreenStandIn.dialog_keys(ctx.dir) == []
    assert {:ok, []} = Acts.rows(acts, act: "answer_startup")
  end

  # Both dialogs in one start, in a main session's configured checkout: the rule presses the
  # trust dialog, then the imports dialog, each once, each its own act.
  test "a trust dialog then an imports dialog in one start are each answered once", ctx do
    acts = acts(ctx)

    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.322", stand_in_idle(), dialogs: [:trust, :imports])

    sessions = sessions(ctx, acts: acts)

    launch =
      SessionsSetup.launch(ctx, :at_start)
      |> Keyword.merge(claude: claude, cwd: ctx.repo, trusted: :checkout)

    assert {:ok, _} = Sessions.start(sessions, "t10", ctx.account, launch)
    assert %{status: "running", trust: "checkout", cwd: cwd} = row(ctx, "t10")
    assert ScreenStandIn.dialog_keys(ctx.dir) == ["down", "enter", "down", "enter"]
    assert File.exists?(Path.join(ctx.dir, "trusted"))
    assert File.read!(Path.join(ctx.dir, "imports")) == "yes"
    assert [one, two] = assert_rule_acts(acts, "t10", "checkout", cwd, 2)
    assert Enum.sort([kind(one), kind(two)]) == ["imports", "trust"]

    assert %{trust: %{mark: "sent"}, imports: %{mark: "sent"}} =
             Dialog.answers(row(ctx, "t10"))
  end

  defp kind(act), do: JSON.decode!(act.state)["dialog"]

  # F-749: Claude Code 2.1.354 asks about each `--add-dir` directory no mark covers, and a Yes
  # lasts one session. The start marks the session's due directory first, so it never asks;
  # a start again finds the mark there.
  test "a start on 2.1.354 marks its due directory, so no added-directory dialog shows", ctx do
    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.354", stand_in_idle(), dialogs: [:add_dir], marks: true)

    sessions = sessions(ctx)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.put(:claude, claude)
    due = Sessions.due_dir(ctx.dir, "t11")

    assert {:ok, %{pid: pid}} = Sessions.start(sessions, "t11", ctx.account, launch)
    assert %{status: "running", release: "2.1.354"} = row(ctx, "t11")
    assert ["--add-dir", ^due] = ScreenStandIn.argvs(ctx.dir) |> hd() |> added()
    assert read_state!(ctx.account)["projects"][due] == %{"hasTrustDialogAccepted" => true}
    assert ScreenStandIn.dialog_keys(ctx.dir) == []
    refute File.exists?(Path.join(ctx.dir, "add_dir"))
    refute File.exists?(lock(ctx.account))

    settled!(ctx, pid)
    assert {:ok, :stopped} = Sessions.stop(sessions, "t11", press: @press)
    assert {:ok, _} = Sessions.start(sessions, "t11", ctx.account, launch)
    assert ScreenStandIn.dialog_keys(ctx.dir) == []
  end

  # The mark refused for as long as the start tries, in a worktree the framework made: the
  # dialog is drawn, and the operator's rule, which names that folder, does not press it
  # (F-1097, `Break_Dialog_AddDirByRule`). The test above holds only by the mark.
  test "a due mark refused on 2.1.354 leaves the added-directory dialog to a person", ctx do
    claude =
      ScreenStandIn.write!(ctx.dir, "2.1.354", stand_in_idle(), dialogs: [:add_dir], marks: true)

    acts = acts(ctx)
    sessions = sessions(ctx, acts: acts)
    File.mkdir!(lock(ctx.account))
    launch = Keyword.put(tree_launch(ctx, "unit/t12"), :claude, claude)

    assert {:unknown, {:dialog, :add_dir}} = Sessions.start(sessions, "t12", ctx.account, launch)
    assert %{status: "dialog", trust: "worktree"} = Agents.get(ctx.agents, "t12")
    assert read_state!(ctx.account) == @state
    assert ScreenStandIn.dialog_keys(ctx.dir) == [] and ScreenStandIn.added(ctx.dir) == []
    assert {:ok, []} = Acts.rows(acts, act: "answer_startup")
  end

  defp added(argv), do: argv |> Enum.drop_while(&(&1 != "--add-dir")) |> Enum.take(2)

  # A move resumes its session on the other account with the row's worktree, as
  # `Mover` does (`Sessions.resume/6`): the mark is written there before that start.
  test "a resume on another account marks the tree on that account first", ctx do
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work", "spare"])
    {:ok, spare} = Accounts.prepare(accounts, "spare", %{})
    File.mkdir_p!(Path.join(spare.config_dir, "sessions"))
    write_state!(spare)

    dirs = %{"work" => ctx.account.config_dir, "spare" => spare.config_dir}
    db = Path.join(ctx.dir, "registry.db")

    registry =
      start_supervised!(
        Supervisor.child_spec({Registry, programs: programs(), accounts: dirs, db: db},
          id: :both
        )
      )

    sessions = sessions(ctx, registry: registry)
    path = Path.join([ctx.root, "app", "t4"])

    assert {:ok, %{pid: pid}} =
             Sessions.start(sessions, "t4", ctx.account, tree_launch(ctx, "unit/t4"))

    settled!(ctx, pid)
    assert {:ok, :stopped} = Sessions.stop(sessions, "t4", press: @press)
    refute Map.has_key?(read_state!(spare)["projects"], path)

    launch = tree_launch(ctx, "unit/t4")
    assert {:ok, _} = Sessions.resume(sessions, "t4", spare, "earlier-4", launch)
    assert %{account: "spare", worktree: "reused; trusted"} = row(ctx, "t4")
    assert read_state!(spare)["projects"][path] == %{"hasTrustDialogAccepted" => true}
    assert ScreenStandIn.dialog_keys(ctx.dir) == []
  end

  # A start answers once the session file names its process, which may be inside the start
  # prompt's turn: the file says `busy` until that turn ends, and a stop is refused
  # `{:not_idle, "busy"}` until then. A stop right after a start waits for the stand-in's
  # announce of that turn's end (`ScreenStandIn.settled/2`).
  defp settled!(ctx, pid),
    do: assert({:ok, _} = await(fn -> ScreenStandIn.settled(ctx.dir, pid) end, scaled(30_000)))

  defp sessions(ctx, extra \\ []) do
    spec =
      Supervisor.child_spec({Sessions, Keyword.merge(ctx.opts, extra)},
        id: make_ref(),
        restart: :temporary
      )

    start_supervised!(spec)
  end

  defp acts(ctx) do
    spec = {Acts, db: Path.join(ctx.dir, "acts.db"), start_id: "t", host: "test", instance: "a"}
    start_supervised!(spec)
  end

  # The rule's press is one act, by the framework, the rule and the folder in its detail,
  # settled verified once the press's answer comes back, which may be after the start's.
  defp assert_rule_act(acts, name, rule, folder),
    do: assert_rule_acts(acts, name, rule, folder, 1)

  # `count` such acts, each settled, by the framework, its detail naming the rule and folder.
  defp assert_rule_acts(acts, name, rule, folder, count) do
    assert {:ok, rows} =
             await(fn ->
               with {:ok, rows} <- Acts.rows(acts, act: "answer_startup", target: name),
                    true <- length(rows) == count,
                    true <- Enum.all?(rows, &(&1.status == "settled")) do
                 {:ok, rows}
               else
                 _ -> nil
               end
             end)

    for act <- rows do
      assert %{actor: "framework", outcome: "verified", detail: detail} = act
      assert detail =~ "operator_rule" and detail =~ rule and detail =~ folder
    end

    rows
  end

  defp tree_launch(ctx, branch) do
    project = %{
      name: "app",
      repo: ctx.repo,
      trunk: "main",
      remote: nil,
      setup: [],
      setup_timeout: scaled(10_000),
      env: %{"HOME" => ctx.dir}
    }

    SessionsSetup.launch(ctx, :at_start)
    |> Keyword.delete(:cwd)
    |> Keyword.put(:claude, ctx.claude)
    |> Keyword.put(:worktree, %{project: project, branch: branch})
  end

  defp state_file(account), do: Path.join(account.config_dir, ".claude.json")
  defp lock(account), do: state_file(account) <> ".lock"

  defp write_state!(account) do
    File.write!(state_file(account), JSON.encode!(@state))
    File.chmod!(state_file(account), 0o600)
  end

  defp read_state!(account), do: account |> state_file() |> File.read!() |> JSON.decode!()

  defp row(ctx, name), do: Table.get(ctx.table, "test", name)

  # git in an empty environment, on this test's own repository only.
  defp git!(ctx, args) do
    {out, status} =
      System.cmd(program!(:env), ["-i", "HOME=#{ctx.dir}", program!(:git) | args],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("git #{inspect(args)}: #{out}")
    out
  end
end
