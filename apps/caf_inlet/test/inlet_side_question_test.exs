defmodule CodingAgentFramework.InletSideQuestionTest do
  @moduledoc """
  The side question's three calls (F-1103, `model/tla/SideQuestion.tla`): on a real tmux server with
  the stand-in, which draws 2.1.358's panel and keeps each key the panel takes; and on the `Tmux`
  fake, whose pane keeps every write, for each refusal that must send none.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Inlet, Screen, ScreenStandIn, Tmux}
  alias CodingAgentFramework.Tmux.{CLI, Fake}

  @release "2.1.358"
  @question "Say only OK."
  @empty %{state: :idle, box: :empty}
  # A held call whose last start comes soon: it must be answered then, and not by the close.
  @subject_late 1_200

  describe "on a real pane" do
    setup do
      dir = test_dir()
      {:ok, server} = CLI.new(programs(), {:socket, Path.join(dir, "tmux.sock")})
      on_exit(fn -> Tmux.kill_server(server) end)
      on_exit(fn -> end_recorded(dir) end)
      {:ok, dir: dir, server: server, inlet: inlet(server, :one)}
    end

    test "opens, reads each answer, and closes with one Escape", ctx do
      alpha = open(ctx, "alpha")
      ScreenStandIn.side_answer!(alpha, :pending)
      assert {:ok, :open} = side_open(ctx, "alpha")
      assert {:ok, :pending} = look(ctx, "alpha")

      for answer <- [:failed, :drawn] do
        ScreenStandIn.side_answer!(alpha, answer)
        key(ctx, "alpha", "z")
        assert {:ok, ^answer} = await(fn -> seen(look(ctx, "alpha"), answer) end)
      end

      assert {:ok, {:closed, @empty}} = close(ctx, "alpha")
      assert ScreenStandIn.side_keys(alpha) == ["z", "z", "esc"]
      assert ScreenStandIn.submitted(alpha) == ["/btw " <> @question]
      assert {:ok, {:screen, @empty}} = look(ctx, "alpha")
      assert {:ok, {:gone, @empty}} = close(ctx, "alpha")
    end

    test "closes while the answer is still written", ctx do
      alpha = open(ctx, "alpha")
      ScreenStandIn.side_answer!(alpha, :pending)
      assert {:ok, :open} = side_open(ctx, "alpha")
      assert {:ok, {:closed, @empty}} = close(ctx, "alpha")
    end

    # NoKeyIntoPanel and OthersPass.
    test "holds the session's other calls until the close, and no other session's", ctx do
      alpha = open(ctx, "alpha")
      beta = open(ctx, "beta")
      assert {:ok, :open} = side_open(ctx, "alpha")

      # A write that the close comes too late for is answered busy, and so is an interrupt.
      assert {:refused, :busy} = type(ctx, "alpha", "late", timeout: @subject_late)

      assert {:refused, :busy} =
               Inlet.interrupt(ctx.inlet, "alpha", release: @release, timeout: @subject_late)

      waits = Task.async(fn -> type(ctx, "alpha", "after") end)
      assert {:ok, :sent} = type(ctx, "beta", "beside")
      assert {:refused, {:panel, @question}} = side_open(ctx, "alpha")
      assert Task.yield(waits, 0) == nil

      assert {:ok, {:closed, @empty}} = close(ctx, "alpha")
      assert {:ok, :sent} = Task.await(waits, scaled(20_000))
      assert ScreenStandIn.side_keys(alpha) == ["esc"]
      assert {:ok, ["/btw " <> @question, "after"]} == submitted(alpha, 2)
      assert {:ok, ["beside"]} = submitted(beta, 1)
    end

    # OwnCloses, LeftOpen's guard: nobody closes it.
    test "the hold's end closes the panel, and the waiting write goes", ctx do
      alpha = open(ctx, "alpha")
      assert {:ok, :open} = side_open(ctx, "alpha", hold: 500)
      assert {:ok, :sent} = type(ctx, "alpha", "after")
      assert ScreenStandIn.side_keys(alpha) == ["esc"]
      assert {:ok, ["/btw " <> @question, "after"]} == submitted(alpha, 2)
    end

    # OwnCloses, ByMemory's guard: the new process never opened it.
    test "a panel left across a restart is found and closed by its question", ctx do
      alpha = open(ctx, "alpha")
      assert {:ok, :open} = side_open(ctx, "alpha")
      :ok = stop_supervised(:one)
      ctx = %{ctx | inlet: inlet(ctx.server, :two)}

      # A write meanwhile sends the panel no key, not the redraw key either.
      assert {:unknown, {:screen, :unrecognized}} = type(ctx, "alpha", "early")
      assert {:refused, {:screen, :unrecognized}} = type(ctx, "alpha", "early")
      assert {:refused, {:panel, @question}} = side_open(ctx, "alpha")
      assert {:ok, :drawn} = look(ctx, "alpha")
      assert {:ok, {:closed, @empty}} = close(ctx, "alpha")
      assert ScreenStandIn.side_keys(alpha) == ["esc"]
      assert {:ok, :sent} = type(ctx, "alpha", "after")
    end

    # ClosesOnlyOwn and NotOverAPerson.
    test "a person's own panel gets no key, in place of ours too", ctx do
      alpha = open(ctx, "alpha")
      assert {:ok, :open} = side_open(ctx, "alpha")
      key(ctx, "alpha", "Escape")
      {:ok, _} = await(fn -> seen(look(ctx, "alpha"), {:screen, @empty}) end)
      {:ok, pane} = pane(ctx, "alpha")
      {:ok, :sent} = Tmux.write(ctx.server, pane, "alpha", {:line, "/btw theirs"})
      {:ok, _} = await(fn -> seen(look(ctx, "alpha"), {:panel, "theirs"}) end)

      assert {:refused, {:panel, "theirs"}} = close(ctx, "alpha")
      # Our panel is gone, so nothing is held: a write is answered at once, with no key.
      assert {:unknown, {:screen, :unrecognized}} = type(ctx, "alpha", "over")
      assert {:refused, {:panel, "theirs"}} = side_open(ctx, "alpha")
      assert ScreenStandIn.side_keys(alpha) == ["esc"]
      assert {:ok, {:panel, "theirs"}} = look(ctx, "alpha")
    end

    # GoneDrops: the Enter went and the panel is late.
    test "a panel not seen in time keeps the session held, and the hold's end closes it", ctx do
      alpha = open(ctx, "alpha")
      ScreenStandIn.side_answer!(alpha, :hidden)
      assert {:unknown, {:not_open, _}} = side_open(ctx, "alpha", hold: scaled(4_000))
      assert {:ok, {:gone, @empty}} = close(ctx, "alpha")
      assert {:refused, :busy} = type(ctx, "alpha", "late", timeout: @subject_late)
      ScreenStandIn.side_answer!(alpha, :drawn)
      key(ctx, "alpha", "z")
      assert {:ok, _} = await(fn -> esc(alpha) end, scaled(20_000))
      assert ScreenStandIn.side_keys(alpha) == ["z", "esc"]
      assert {:ok, :sent} = type(ctx, "alpha", "after")
    end

    test "a session that ends is no longer held", ctx do
      open(ctx, "alpha")
      open(ctx, "beta")
      assert {:ok, :open} = side_open(ctx, "alpha")
      {:ok, :killed} = Tmux.kill_session(ctx.server, "alpha")
      assert {:refused, :no_pane} = close(ctx, "alpha")
      assert {:refused, :no_pane} = type(ctx, "alpha", "gone")
    end
  end

  describe "sends no key" do
    setup do
      {:ok, fake} = Fake.start_link(key: {"laptop", "fake"})
      server = Fake.new(fake, {"laptop", "fake"})
      {:ok, pane} = Tmux.new_session(server, "alpha", [program!(:cat)], size: {200, 50})
      {:ok, _} = Tmux.new_session(server, "beta", [program!(:cat)])
      Fake.set_screen(server, pane, fixture("side-question-closed.txt"))
      inlet = start_supervised!({Inlet, tmux: server, see: 50})
      {:ok, server: server, pane: pane, inlet: inlet}
    end

    test "for a release whose panel can't be read, or none", ctx do
      assert {:refused, {:unknown_command, "/btw"}} = side_open(ctx, "alpha", release: "2.1.354")
      assert {:refused, {:unknown_release, "0.0.1"}} = side_open(ctx, "alpha", release: "0.0.1")
      assert {:refused, :no_release} = side_open(ctx, "alpha", release: nil)
      opts = [release: "2.1.354"]

      assert {:refused, {:unknown_command, _}} =
               Inlet.side_look(ctx.inlet, "alpha", @question, opts)

      assert {:refused, {:unknown_command, _}} =
               Inlet.side_close(ctx.inlet, "alpha", @question, opts)

      assert Fake.received(ctx.server, ctx.pane) == []
    end

    test "for a question that is not one line that fits", ctx do
      for bad <- ["", " go", "go ", "a\nb", "a\eb", nil],
          do: assert({:refused, {:bad_question, ^bad}} = side_open(ctx, "alpha", question: bad))

      long = String.duplicate("a", 200)
      assert {:refused, {:too_long, 196}} = side_open(ctx, "alpha", question: long)
      assert Fake.received(ctx.server, ctx.pane) == []
    end

    test "into a turn, over text, a panel or a screen it can't read", ctx do
      turn = fn -> {:refused, :running} end
      assert {:refused, {:turn, :running}} = side_open(ctx, "alpha", turn: turn)

      for {name, why} <- [
            {"text-typed",
             {:screen, %{state: :idle, box: {:text, "hello from the capture script"}}}},
            {"side-question-answered-wide", {:panel, "go side"}}
          ] do
        Fake.set_screen(ctx.server, ctx.pane, fixture(name <> ".txt"))
        assert {:refused, ^why} = side_open(ctx, "alpha")
      end

      Fake.set_screen(ctx.server, ctx.pane, fixture("turn-running.txt"))
      assert {:refused, {:screen, %{state: :running}}} = side_open(ctx, "alpha")
      Fake.set_screen(ctx.server, ctx.pane, "half a dr")
      assert {:refused, {:screen, :unrecognized}} = side_open(ctx, "alpha")
      assert {:refused, {:screen, :unrecognized}} = close(ctx, "alpha")
      assert {:refused, :no_pane} = side_open(ctx, "gamma")
      assert Fake.received(ctx.server, ctx.pane) == []
    end

    # OnlyWhenQuiet: every terminal at the session, and only those.
    test "beside a person whose last input came within the quiet time", ctx do
      :ok = Fake.attach(ctx.server, "/dev/ttys1", "alpha")
      :ok = Fake.attach(ctx.server, "/dev/ttys2", "alpha")
      :ok = Fake.attach(ctx.server, "/dev/ttys3", "beta")
      :ok = Fake.quiet(ctx.server, "/dev/ttys1", 500)

      # tmux counts whole seconds: 120 may be a moment under two minutes.
      for seconds <- [0, 119, 120] do
        :ok = Fake.quiet(ctx.server, "/dev/ttys2", seconds)
        why = {:client_active, %{tty: "/dev/ttys2", quiet: seconds}}
        assert {:refused, ^why} = side_open(ctx, "alpha")
      end

      assert Fake.received(ctx.server, ctx.pane) == []

      # Past it the keys go. The fake draws nothing, so the question is never seen in the box.
      :ok = Fake.quiet(ctx.server, "/dev/ttys2", 121)
      assert {:unknown, {:not_seen, _}} = side_open(ctx, "alpha")
      assert Fake.received(ctx.server, ctx.pane) == [{:text, "/btw " <> @question}]
    end
  end

  defp inlet(server, id),
    do: start_supervised!({Inlet, tmux: server, see: scaled(2_000)}, id: id)

  # A stand-in in a directory of its own, so its keys are its own.
  defp open(ctx, name) do
    dir = Path.join(ctx.dir, name)
    File.mkdir_p!(dir)
    script = ScreenStandIn.write!(dir, @release)
    {:ok, pane} = Tmux.new_session(ctx.server, name, [script], size: {200, 50})

    {:ok, _} =
      await(fn ->
        with {:ok, %{text: text}} <- Tmux.capture(ctx.server, pane, name),
             do: seen(Screen.read(text, @release), @empty)
      end)

    dir
  end

  defp side_open(ctx, name, opts \\ []) do
    {question, opts} = Keyword.pop(opts, :question, @question)
    all = [turn: fn -> :ok end, quiet: 120_000, hold: scaled(60_000)] ++ own()
    Inlet.side_open(ctx.inlet, name, question, Keyword.merge(all, opts))
  end

  defp look(ctx, name), do: Inlet.side_look(ctx.inlet, name, @question, own())
  defp close(ctx, name), do: Inlet.side_close(ctx.inlet, name, @question, own())
  defp own, do: [release: @release, timeout: scaled(15_000)]

  defp type(ctx, name, text, opts \\ []) do
    all = [buffer: "caf-#{name}", turn: fn -> :ok end] ++ own()
    Inlet.type(ctx.inlet, name, text, Keyword.merge(all, opts))
  end

  defp seen({:ok, wanted} = read, wanted), do: read
  defp seen(other, _wanted), do: {:not_yet, other}

  defp esc(dir) do
    if "esc" in ScreenStandIn.side_keys(dir), do: {:ok, :esc}, else: :no
  end

  # A person's key.
  defp key(ctx, name, key) do
    {:ok, pane} = pane(ctx, name)
    {:ok, :sent} = Tmux.write(ctx.server, pane, name, {:keys, [key]})
  end

  defp pane(ctx, name) do
    {:ok, panes} = Tmux.list_panes(ctx.server)
    {:ok, Enum.find_value(panes, &(&1.tag == name && &1.pane))}
  end

  defp submitted(dir, n) do
    await(fn ->
      lines = ScreenStandIn.submitted(dir)
      if length(lines) >= n, do: {:ok, lines}, else: lines
    end)
  end

  defp fixture(name), do: File.read!(Path.join(ScreenStandIn.fixtures(@release), name))
end
