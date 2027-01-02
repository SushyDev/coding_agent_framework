defmodule CodingAgentFramework.SessionsEndUnconfirmedTest do
  @moduledoc """
  The end of an interactive delegate whose start was never confirmed (F-841, `Dialog.tla` with
  `EndsUnconfirmed`): its row `starting` or `unknown`, no dialog `Sessions.Dialog` takes on its
  pane. Over a real `Sessions`, `Inlet`, git, dtach and tmux in this test's own directory, with
  the screen stand-in for Claude Code 2.1.354. Each test names the property it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Holder, Inlet, ScreenStandIn, Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.Table

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  setup {SessionsSetup, :sessions}

  setup ctx do
    repo = Path.join(ctx.dir, "repo")
    git!(ctx, ["init", "-q", "-b", "main", repo])
    commit = ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty"]
    git!(ctx, ["-C", repo | commit ++ ["-m", "init"]])
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    # The setup's own `Sessions` reads no pane; one `Sessions` settles these rows, this one.
    :ok = stop_supervised(Sessions)
    opts = ctx.opts ++ [inlet: inlet, look: 50]
    sessions = start_supervised!(Supervisor.child_spec({Sessions, opts}, restart: :temporary))
    {:ok, repo: repo, sessions: sessions}
  end

  # A dialog `Screen` does not know: the start is unknown at its deadline. Its end reads the
  # held record and sends SIGTERM; no key is pressed. (F-841 was found on the added-directory
  # dialog, which `Sessions` takes since F-1097.)
  # EndEnds, TermsOnlyHeld, EndedIsGone, NeverRefused.
  test "an end of an unknown delegate on a dialog it does not take ends its process", ctx do
    opts = [unknown_dialog: true, session_file: false]
    claude = ScreenStandIn.write!(ctx.dir, "2.1.354", stand_in_idle(), opts)
    start = start_task(ctx, "d1", delegate(ctx, claude))

    assert {:ok, _} = await(fn -> if ScreenStandIn.argvs(ctx.dir) != [], do: {:ok, :ran} end)
    assert {:ok, _} = row_when(ctx, "d1", &(&1.release == "2.1.354"))
    Agent.update(ctx.clock, &(&1 + 3_600_000))
    assert {:unknown, _} = Task.await(start, scaled(30_000))
    assert %{status: "unknown", role: "parent", kind: "delegate"} = row(ctx, "d1")
    assert {:ok, :live} = Holder.state(ctx.holder, "d1")

    assert {:ok, :stopped} =
             Sessions.stop(ctx.sessions, "d1", press: @press, timeout: scaled(10_000))

    assert %{status: "refused", reason: "stopped"} = row(ctx, "d1")
    refute match?({:ok, :live}, Holder.state(ctx.holder, "d1"))
    assert ScreenStandIn.dialog_keys(ctx.dir) == []

    assert {:refused, {:not_running, "refused"}} =
             Sessions.stop(ctx.sessions, "d1", press: @press)
  end

  # A start in its worktree's setup holds no record yet: its end is refused `unread`, nothing
  # is signaled and the name is not held. Once the hold is there, the next end reads the record
  # and ends the start, which answers refused. UnreadOnlyUnread, NeverRefused, TermsOnlyHeld.
  test "an end refused unread before the hold, then asked again, ends the start", ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.354", stand_in_idle(), session_file: false)
    gate = Path.join(ctx.dir, "gate")
    start = start_task(ctx, "d2", tree_delegate(ctx, claude, "unit/d2", gate))
    assert {:ok, _} = row_when(ctx, "d2", &(&1.status == "starting"))

    assert {:refused, {:unread, {:not_held, :tree}}} =
             Sessions.stop(ctx.sessions, "d2", press: @press)

    File.write!(gate, "")
    assert {:ok, _} = await(fn -> if ScreenStandIn.argvs(ctx.dir) != [], do: {:ok, :ran} end)
    assert {:ok, :live} = Holder.state(ctx.holder, "d2")

    assert {:ok, :stopped} =
             Sessions.stop(ctx.sessions, "d2", press: @press, timeout: scaled(10_000))

    assert {:refused, :stopped} = Task.await(start, scaled(30_000))
    assert %{status: "refused", reason: "stopped"} = row(ctx, "d2")
    refute match?({:ok, :live}, Holder.state(ctx.holder, "d2"))
  end

  # A refused end holds the name for no step, so ends asked again and again leave the start to
  # go on: each is refused `unread`, never `:stopping`, and the start is confirmed once its
  # session file names its process. GoesOn, as `stop_unconfirmed/5` keeps it: the read and the
  # answer are in the stop's own call.
  test "ends asked again and again do not keep a start from its confirm", ctx do
    claude = ScreenStandIn.write!(ctx.dir, "2.1.354", stand_in_idle())
    gate = Path.join(ctx.dir, "gate")
    start = start_task(ctx, "d3", tree_delegate(ctx, claude, "unit/d3", gate))
    assert {:ok, _} = row_when(ctx, "d3", &(&1.status == "starting"))

    for _ <- 1..20 do
      assert {:refused, {:unread, {:not_held, :tree}}} =
               Sessions.stop(ctx.sessions, "d3", press: @press)
    end

    File.write!(gate, "")
    assert {:ok, %{pid: pid}} = Task.await(start, scaled(30_000))
    assert %{status: "running", pid: ^pid, kind: "delegate"} = row(ctx, "d3")
    assert {:ok, :live} = Holder.state(ctx.holder, "d3")
  end

  defp start_task(ctx, name, launch) do
    Task.async(fn ->
      Sessions.start(ctx.sessions, name, ctx.account, launch, timeout: scaled(60_000))
    end)
  end

  # An interactive delegate of main session `m1`: role parent, kind delegate, as `Delegates`
  # launches one.
  defp delegate(ctx, claude) do
    SessionsSetup.launch(ctx, :at_start)
    |> Keyword.merge(claude: claude, kind: :delegate, parent: "m1")
  end

  # In a worktree whose setup waits for `gate`, bounded by its own deadline. The setup's
  # environment has no PATH, so its programs are named by their paths.
  defp tree_delegate(ctx, claude, branch, gate) do
    project = %{
      name: "app",
      repo: ctx.repo,
      trunk: "main",
      remote: nil,
      setup: [[program!(:sh), "-c", shell_until_file(gate)]],
      setup_timeout: scaled(30_000),
      env: %{"HOME" => ctx.dir}
    }

    delegate(ctx, claude)
    |> Keyword.delete(:cwd)
    |> Keyword.put(:worktree, %{project: project, branch: branch})
  end

  defp row(ctx, name), do: Table.get(ctx.table, "test", name)

  defp row_when(ctx, name, ready?) do
    await(fn ->
      row = row(ctx, name)
      if row && ready?.(row), do: {:ok, row}, else: row
    end)
  end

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
