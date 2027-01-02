defmodule CodingAgentFramework.SessionsUnreadWaitTest do
  @moduledoc """
  A person is told of a session that waits at a dialog nobody can read (F-1095, `Inlet.tla`'s
  LookUnread, SessionsRestart and Look), over a real `Sessions`, `Inlet`, `Intake`, `Registry`,
  dtach and tmux, with the screen stand-in for Claude Code.

  With `@tag look: :asked` a look runs only when the test asks for one, so each test counts its
  looks. `aged/1` then moves the first look one interval back, in place of waiting for it.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Inlet, Intake, Registry, ScreenStandIn, Sessions}
  alias CodingAgentFramework.{SessionsSetup, Tmux}
  alias CodingAgentFramework.Sessions.{Agents, Table, Unread}

  doctest CodingAgentFramework.Sessions.Unread

  @release "2.1.322"
  # An interval no test outlasts.
  @asked 3_600_000
  @permission %{"status" => "waiting", "waitingFor" => "permission prompt"}

  setup {SessionsSetup, :sessions}

  setup ctx do
    inlet = start_supervised!({Inlet, tmux: ctx.server, see: scaled(2_000)})
    look = if ctx[:look] == :asked, do: @asked, else: 50
    spec = {Sessions, ctx.opts ++ [inlet: inlet, look: look]}
    spec = Supervisor.child_spec(spec, id: :looks, restart: :temporary)
    {:ok, spec: spec, sessions: start_supervised!(spec)}
  end

  # The stand-in written with `stand_in` and started as `alpha`; its pid.
  defp start(ctx, stand_in) do
    claude = ScreenStandIn.write!(ctx.dir, @release, stand_in_idle(), stand_in)
    launch = SessionsSetup.launch(ctx, :at_start) |> Keyword.delete(:prompt)
    launch = Keyword.put(launch, :claude, claude)
    assert {:ok, %{pid: pid}} = Sessions.start(ctx.sessions, "alpha", ctx.account, launch)
    {:ok, _} = Registry.read(ctx.registry)
    pid
  end

  # The session file says `fields` from now on, renamed into place as Claude Code writes it, and
  # the `Registry` has read it.
  defp says!(ctx, pid, fields) do
    path = Path.join([ctx.account.config_dir, "sessions", "#{pid}.json"])

    {:ok, json} =
      await(fn ->
        with {:ok, bytes} <- File.read(path),
             {:ok, %{"status" => _} = json} <- JSON.decode(bytes),
             do: {:ok, json}
      end)

    json = json |> Map.delete("waitingFor") |> Map.merge(fields)
    File.write!(path <> ".tmp", JSON.encode!(json))
    File.rename!(path <> ".tmp", path)
    {:ok, _} = Registry.read(ctx.registry)
  end

  defp row(ctx), do: Table.get(ctx.table, "test", "alpha")
  defp prompt(ctx), do: Agents.unreadable(row(ctx))

  # One look, over once the read it asked for is applied.
  defp look(ctx) do
    send(ctx.sessions, :look)

    {:ok, state} =
      await(fn ->
        state = state_of(ctx.sessions)
        if state.menus == %{}, do: {:ok, state}
      end)

    state.unread["alpha"]
  end

  defp aged(ctx) do
    :sys.replace_state(
      ctx.sessions,
      fn state ->
        update_in(state.unread["alpha"], fn {start, first} -> {start, first - @asked} end)
      end,
      scaled(5_000)
    )
  end

  defp two_looks(ctx) do
    assert {_start, _first} = look(ctx)
    assert prompt(ctx) == nil
    aged(ctx)
    assert look(ctx) == nil
    assert %{"by" => "look"} = field = prompt(ctx)
    field
  end

  # Two looks that neither open a prompt nor count as a first one.
  defp silent(ctx) do
    for _ <- 1..2, do: assert({look(ctx), prompt(ctx)} == {nil, nil})
  end

  defp pane(ctx) do
    {:ok, panes} = Tmux.list_panes(ctx.server)
    Enum.find_value(panes, &(&1.tag == "alpha" && &1.pane))
  end

  defp key!(ctx, key),
    do: assert({:ok, :sent} = Tmux.write(ctx.server, pane(ctx), "alpha", {:keys, [key]}))

  test "an unknown hint opens the prompt with no message typed; the menu, once read, has its card",
       ctx do
    start(ctx, permission: {:hint, "n to add a note"})
    {:ok, field} = await(fn -> if field = prompt(ctx), do: {:ok, field} end, scaled(10_000))
    assert field["by"] == "look"

    # No key reached the dialog.
    assert ScreenStandIn.menu_answer(ctx.dir) == nil
    assert {ScreenStandIn.redraws(ctx.dir), ScreenStandIn.escapes(ctx.dir)} == {0, 0}

    :ok = ScreenStandIn.ask_command!(ctx.dir, @release, "ls")
    key!(ctx, "C-o")

    assert {:ok, nil} =
             await(fn -> if Agents.menu(row(ctx)), do: {:ok, prompt(ctx)} end, scaled(10_000))
  end

  @tag look: :asked
  test "one look is not enough, nor two within an interval, and more looks keep one prompt",
       ctx do
    pid = start(ctx, garbled: true)
    says!(ctx, pid, @permission)

    first = look(ctx)
    assert {_start, _ms} = first
    assert look(ctx) == first
    assert prompt(ctx) == nil

    aged(ctx)
    assert look(ctx) == nil
    assert %{"by" => "look"} = field = prompt(ctx)

    silent = for _ <- 1..2, do: {look(ctx), prompt(ctx)}
    assert silent == [{nil, field}, {nil, field}]

    says!(ctx, pid, %{"status" => "busy"})
    assert {look(ctx), prompt(ctx)} == {nil, nil}
  end

  @tag look: :asked
  test "a restart between the two looks asks for two again, and one after keeps the prompt",
       ctx do
    pid = start(ctx, garbled: true)
    says!(ctx, pid, @permission)
    assert {_start, _ms} = look(ctx)

    ctx = restarted(ctx)
    field = two_looks(ctx)

    ctx = restarted(ctx)
    for _ <- 1..2, do: assert({look(ctx), prompt(ctx)} == {nil, field})
  end

  defp restarted(ctx) do
    :ok = stop_supervised!(:looks)
    %{ctx | sessions: start_supervised!(ctx.spec)}
  end

  # `Mailbox` asks by `Sessions.unreadable/3`. Its prompt's redraw key is spent, so only a screen
  # that reads, a way out or the end closes it.
  @tag look: :asked
  test "both openers give one prompt, and it is the write's from then on", ctx do
    pid = start(ctx, garbled: true)
    says!(ctx, pid, @permission)

    %{"at" => at} = two_looks(ctx)
    assert {:ok, :open} = Sessions.unreadable(ctx.sessions, "alpha")
    assert %{"at" => ^at} = field = prompt(ctx)
    refute Map.has_key?(field, "by")

    # An interrupt that leaves the dialog standing closes it, and two looks open it again.
    assert {:unknown, {:screen, :unrecognized}} =
             Sessions.answer_unreadable(ctx.sessions, "alpha", at, :interrupt)

    assert prompt(ctx) == nil
    assert {_start, _ms} = look(ctx)
    aged(ctx)

    write = Task.async(fn -> Sessions.unreadable(ctx.sessions, "alpha") end)
    assert look(ctx) == nil
    assert {:ok, answer} = Task.await(write, scaled(10_000))
    assert answer in [:opened, :open]
    assert %{"at" => _} = field = prompt(ctx)
    refute Map.has_key?(field, "by")

    says!(ctx, pid, %{"status" => "idle"})
    assert {look(ctx), prompt(ctx)} == {nil, field}
    key!(ctx, "C-o")

    assert {:ok, _} =
             await(fn -> if {look(ctx), prompt(ctx)} == {nil, nil}, do: {:ok, :closed} end)
  end

  @tag look: :asked
  test "no prompt for a person's panel, a held request, a move, a start, an end or a failed read",
       ctx do
    intake = start_supervised!({Intake, db: Path.join(ctx.dir, "caf.db"), host: "test"})
    pid = start(ctx, garbled: true)
    id = row(ctx).id

    says!(ctx, pid, %{"status" => "waiting", "waitingFor" => "dialog open"})
    silent(ctx)
    says!(ctx, pid, @permission)

    # A request `Intake` holds has its card. Once it is settled, the wait counts.
    body = %{"hook_event_name" => "PermissionRequest", "session_id" => row(ctx).session_id}
    call = %{"tool_use_id" => "t1", "tool_name" => "Bash", "tool_input" => %{"command" => "ls"}}
    body = Map.merge(body, call)
    assert {:ok, {:held, held, ref, _wait}} = Intake.post(intake, "work", JSON.encode!(body))
    silent(ctx)
    answer = Task.async(fn -> Intake.answer(intake, held, :allow, by: "sam") end)
    # This process posted, so it is the holder that writes the decision, as the hook's plug does.
    assert_receive {^ref, {:decision, _allow}}, scaled(5_000)
    Intake.written(intake, held, ref)
    assert {:ok, _} = Task.await(answer, scaled(10_000))
    assert {_start, _ms} = look(ctx)

    for {on, off} <- [
          {[end_asked: 1], [end_asked: nil]},
          {[status: "starting"], [status: "running"]}
        ] do
      Table.update(ctx.table, id, on)
      look(ctx)
      aged_if_kept(ctx)
      look(ctx)
      Table.update(ctx.table, id, off)
      assert prompt(ctx) == nil
    end

    move = %{to: "spare", act: 1, deadline: Agent.get(ctx.clock, & &1) + @asked}
    assert {:ok, %{move: "draining"}} = Sessions.begin_move(ctx.sessions, "alpha", move)
    silent(ctx)
    Table.update(ctx.table, id, move: nil, move_to: nil)

    # A read that fails says nothing of the screen: the first look before it still counts.
    first = look(ctx)
    assert {_start, _ms} = first
    assert {:ok, :killed} = Tmux.kill_pane(ctx.server, pane(ctx), "alpha")
    assert look(ctx) == first
    aged(ctx)
    assert {_start, _ms} = look(ctx)
    assert prompt(ctx) == nil
  end

  defp aged_if_kept(ctx), do: if(state_of(ctx.sessions).unread["alpha"], do: aged(ctx))

  test "an open menu card and a usage limit are prompts of the agent, and no file decides nothing" do
    row = %{status: "running", started_at: 5}
    limited = Map.put(row, :usage_limit, ~s({"until":4000000000,"step":"prompt"}))
    menu = Map.put(row, :menu, ~s({"at":1,"start":5,"options":["Yes","No"]}))

    for row <- [limited, menu],
        do: assert(Unread.seen(row, 1, true, 9_000, 5_000) == {:keep, nil})

    assert Unread.seen(row, 1, nil, 9_000, 5_000) == {:keep, 1}
  end
end
