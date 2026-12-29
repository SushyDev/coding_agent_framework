defmodule CodingAgentFramework.SessionsStatusLineTest do
  @moduledoc """
  F-347: a running interactive session's row follows the effort its status line reads. The
  status line command `Accounts.prepare/3` writes keeps each session's newest input, the
  `Registry` reads it beside the session's file, and `Sessions` writes the row's `effort` with
  `effort_source` `status_line`; until then the row keeps its launch's.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, ClaudeStandIn, Registry, Sessions, SessionsSetup}
  alias CodingAgentFramework.Sessions.Table

  setup {SessionsSetup, :sessions}

  setup ctx do
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    {:ok, account} = Accounts.prepare(accounts, "work", %{programs: programs()})
    settings = JSON.decode!(File.read!(account.settings.parent))
    {:ok, accounts: accounts, status_line: settings["statusLine"]["command"]}
  end

  test "two sessions on one account each keep their own reading", ctx do
    {_, high} = own_dir(ctx, "m-high")
    {_, none} = own_dir(ctx, "m-none")

    assert {:ok, _} =
             Sessions.start(ctx.sessions, "m-high", ctx.account, high ++ [effort: "high"])

    assert {:ok, _} = Sessions.start(ctx.sessions, "m-none", ctx.account, none)

    # Before any reading, the launch's word.
    assert %{effort: "high", effort_source: "launch", session_id: high_id} = row(ctx, "m-high")
    assert %{effort: nil, effort_source: nil, session_id: none_id} = row(ctx, "m-none")

    # Claude Code draws each session's status line with its own id; the last to draw on the
    # account is the one the usage file has, and each session keeps its own reading.
    draw(ctx, input(high_id, "low", week: true))
    draw(ctx, input(none_id, "xhigh"))
    read(ctx)

    assert %{effort: "low", effort_source: "status_line"} = row(ctx, "m-high")
    assert %{effort: "xhigh", effort_source: "status_line"} = row(ctx, "m-none")

    {:ok, usage} = Accounts.usage_file(ctx.accounts, "work")
    assert File.read!(usage) =~ high_id

    # A newer reading of one moves only its row; an input with no effort leaves the row as it is.
    draw(ctx, input(none_id, "medium"))
    draw(ctx, input(high_id, nil))
    read(ctx)
    assert %{effort: "low", effort_source: "status_line"} = row(ctx, "m-high")
    assert %{effort: "medium", effort_source: "status_line"} = row(ctx, "m-none")
  end

  test "a resume launches at the level the status line read, its source the launch's", ctx do
    {_, launch} = own_dir(ctx, "m-res")
    assert {:ok, _} = Sessions.start(ctx.sessions, "m-res", ctx.account, launch)
    %{session_id: sid} = row(ctx, "m-res")
    draw(ctx, input(sid, "max"))
    read(ctx)
    assert %{effort: "max", effort_source: "status_line"} = row(ctx, "m-res")

    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "m-res", press: @press)
    assert {:ok, _} = Sessions.resume(ctx.sessions, "m-res", ctx.account, sid, launch)
    assert %{status: "running", effort: "max", effort_source: "launch"} = row(ctx, "m-res")
  end

  # F-469: another connection holds the file's write lock past `Store.busy_bound/0`. A
  # Registry cue that would write the reading is skipped and counted, Sessions lives on, a start
  # answers store_busy, and the next cue writes the reading.
  describe "a busy store (F-469)" do
    test "a cue is skipped, a call answers store_busy, and the next cue writes", ctx do
      {_, launch} = own_dir(ctx, "m-busy")
      assert {:ok, _} = Sessions.start(ctx.sessions, "m-busy", ctx.account, launch)
      %{session_id: sid} = row(ctx, "m-busy")
      draw(ctx, input(sid, "max"))
      assert {:ok, _} = Registry.read(ctx.registry)
      db = Path.join(ctx.dir, "caf.db")
      # The hold tries once, and a part may be writing the file just then.
      assert {:ok, held} = await(fn -> CodingAgentFramework.Store.hold(db) end, scaled(10_000))
      cue = %{topic: "registry:test:work", ids: []}

      log =
        CodingAgentFramework.TestLog.capture_log(
          [format: "$metadata$message\n", metadata: [:pid]],
          fn ->
            Sessions.cue(ctx.sessions, cue)
            # Read between the two: cues queued together are one tick (F-795).
            assert %{busy: %{skipped: 1, streak: 1}} =
                     :sys.get_state(ctx.sessions, scaled(10_000))

            Sessions.cue(ctx.sessions, cue)

            assert %{busy: %{skipped: 2, streak: 2}} =
                     :sys.get_state(ctx.sessions, scaled(10_000))

            {_, other} = own_dir(ctx, "m-other")

            assert Sessions.start(ctx.sessions, "m-other", ctx.account, other) ==
                     {:unknown, :store_busy}
          end
        )

      from = "pid=#{:erlang.pid_to_list(ctx.sessions)}"
      lines = String.split(log, "\n")
      assert Enum.count(lines, &(&1 =~ from and &1 =~ "Sessions skipped a tick")) == 1
      assert %{effort: nil, effort_source: nil} = row(ctx, "m-busy")

      :ok = CodingAgentFramework.Store.let_go(held)
      Sessions.cue(ctx.sessions, cue)
      assert %{} = :sys.get_state(ctx.sessions, scaled(10_000))
      assert %{effort: "max", effort_source: "status_line"} = row(ctx, "m-busy")
      assert %{busy: %{skipped: 2, streak: 0}} = state_of(ctx.sessions)
    end
  end

  # The status line command as Claude Code runs it: the input on its stdin.
  defp draw(ctx, input) do
    path = Path.join(ctx.dir, "input-#{System.unique_integer([:positive])}.json")
    File.write!(path, input)
    assert {_, 0} = System.cmd(program!(:sh), ["-c", ctx.status_line <> " < '#{path}'"])
  end

  # The shape 2.1.322's status line input has, compact as it is sent: `session_id` first, and
  # `effort` only for a model that takes one.
  defp input(id, effort, opts \\ []) do
    effort = if effort, do: ~s(,"effort":{"level":"#{effort}"}), else: ""

    week =
      if opts[:week], do: ~s(,"rate_limits":{"seven_day":{"used_percentage":5}}), else: ""

    ~s({"session_id":"#{id}","model":{"id":"claude-opus","display_name":"Opus"}#{effort}) <>
      ~s(,"remote":{"session_id":"other"}#{week}})
  end

  # The Registry reads, and its cue reaches Sessions; a call after the cue answers once it ran.
  defp read(ctx) do
    assert {:ok, _} = Registry.read(ctx.registry)
    Sessions.cue(ctx.sessions, %{topic: "registry:test:work", ids: []})
    assert %{} = :sys.get_state(ctx.sessions, scaled(10_000))
  end

  defp row(ctx, name), do: Table.get(ctx.table, "test", name)

  defp own_dir(ctx, name) do
    dir = Path.join(ctx.dir, name)
    File.mkdir_p!(dir)
    mode = :at_start
    launch = Keyword.merge(launch(ctx, mode), claude: ClaudeStandIn.write!(dir, mode), cwd: dir)
    {dir, launch}
  end
end
