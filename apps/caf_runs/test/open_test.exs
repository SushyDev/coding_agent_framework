defmodule CodingAgentFramework.RunsOpenTest do
  @moduledoc """
  `Runs.Open` on a real `Scheduler` and a real `Runs.Follow` in the test's own directory (F-918,
  `BackgroundOwner.tla`'s `Answer`): whose run is open, and what follows when a part is silent.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Runs.{Follow, Open}
  alias CodingAgentFramework.Scheduler

  doctest Open

  @here "41 Thu Nov 19 01:00:00 2026"
  @waits "42 Thu Nov 19 01:00:00 2026"
  @away "43 Thu Nov 19 01:00:00 2026"
  @none "44 Thu Nov 19 01:00:00 2026"

  defmodule Running do
    # `Jobs` for the follow: every job goes on.
    @moduledoc false
    use GenServer

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)

    @impl true
    def init(nil), do: {:ok, nil}

    @impl true
    def handle_call(_request, _from, nil), do: {:reply, {:unknown, :stand_in}, nil}

    @impl true
    def handle_cast(_request, nil), do: {:noreply, nil}
  end

  setup do
    dir = test_dir()
    live = fn _key -> :live end

    scheduler =
      start_supervised!(
        {Scheduler,
         db: Path.join(dir, "leases.db"),
         host: "ws",
         resources: %{"slot" => 1},
         holders: %{"run" => each_key(live), "job" => each_key(live)},
         max_wait: 3_600_000}
      )

    follow =
      start_supervised!(
        {Follow,
         dir: Path.join(dir, "follow"),
         jobs: start_supervised!(Running),
         interval: 3_600_000,
         tell: fn _ -> :ok end}
      )

    %{parts: %{scheduler: scheduler, follow: follow}}
  end

  # A run on this host, asked under `module` by the wrapper `caller`.
  defp here(ctx, id, module, caller) do
    Scheduler.request(ctx.parts.scheduler, %{
      id: "run:#{id}",
      class: :heavy,
      module: module,
      account: "a",
      units: %{"slot" => 1},
      holder: {"run", caller}
    })
  end

  # A run on another host: the follow's row, with the owner that was proven, if any.
  defp away(ctx, id, agent, caller, owner) do
    run = %{id: id, agent: agent, key: nil, class: :heavy, command: "mix test"}
    {:ok, _row} = Follow.ask(ctx.parts.follow, Map.merge(run, %{caller: caller, owner: owner}))
  end

  # F-938, `Break_Owed_OverUntold`: an ended run is in no list of open runs, and its notice is
  # stored a moment later. Until then it is named here, and so is a wait held for the agent.
  test "an agent's run whose end is not told yet is named, and its held waits", ctx do
    jobs = start_supervised!(Running, id: :untold_jobs)
    opts = [dir: Path.join(test_dir(), "untold"), jobs: jobs, interval: 3_600_000]
    opts = opts ++ [tell: fn _ -> {:unknown, :stand_in} end]
    follow = start_supervised!({Follow, opts}, id: :untold)
    held = fn "fix-1", ms when ms > 0 -> {:ok, [7]} end
    parts = Map.merge(ctx.parts, %{follow: follow, waits: held})
    away(%{parts: parts}, "run-1", "run-app", "51 x", "fix-1")
    assert Open.ends(parts, "fix-1") == {:ok, ["wait:7"]}

    Follow.ended(follow, "run-1", "ended", "ended exit 0")
    assert Open.agent(parts, "fix-1") == {:ok, %{open: [], ended: nil}}
    assert Open.ends(parts, "fix-1") == {:ok, ["run-1", "wait:7"]}
    assert Open.ends(Map.delete(parts, :waits), "fix-2") == {:ok, []}

    assert {:unknown, :slow} =
             Open.ends(%{parts | waits: fn _, _ -> {:unknown, :slow} end}, "fix-1")

    # F-983: and its tool calls whose outcome comes later, by the call's id.
    calls = fn "fix-1", ms when ms > 0 -> {:ok, [42, "0c5e"]} end
    both = Map.put(parts, :calls, calls)
    assert Open.ends(both, "fix-1") == {:ok, ["run-1", "wait:7", "call:42", "call:0c5e"]}

    assert {:unknown, :no_mcp} =
             Open.ends(%{both | calls: fn _, _ -> {:unknown, :no_mcp} end}, "fix-1")
  end

  # Holds `part` still while `read` runs, so its read has no answer.
  defp silent(part, read) do
    :ok = :sys.suspend(part)
    answer = read.()
    :ok = :sys.resume(part)
    answer
  end

  test "a caller's run is open while it is held, waits, or goes on away; no name is asked", ctx do
    assert Open.callers(ctx.parts, [@here]) == %{@here => :over}
    assert {:ok, _} = here(ctx, "a", "run-app", @here)
    assert {:queued, _} = here(ctx, "b", "run-app", @waits)
    away(ctx, "run-c", "run-app", @away, nil)

    assert Open.callers(ctx.parts, [@here, @waits, @away, @none]) ==
             %{@here => :open, @waits => :open, @away => :open, @none => :over}
  end

  test "with a silent part, only a run the other one holds is open; the rest is not known", ctx do
    assert {:ok, _} = here(ctx, "a", "run-app", @here)
    away(ctx, "run-c", "run-app", @away, nil)
    read = fn -> Open.callers(ctx.parts, [@here, @away], timeout: scaled(200)) end

    assert silent(ctx.parts.follow, read) == %{@here => :open, @away => :unread}
    assert silent(ctx.parts.scheduler, read) == %{@here => :unread, @away => :open}
    assert read.() == %{@here => :open, @away => :open}
  end

  test "an agent's run is told by its proven owner before the name on the wrapper's line", ctx do
    away(ctx, "run-1", "run-app", "51 x", "fix-1")
    away(ctx, "run-2", "fix-1", "52 x", "fix-2")
    away(ctx, "run-3", "fix-3", "53 x", nil)
    away(ctx, "run-4", "fix-3", "54 x", "?")

    assert Open.agent(ctx.parts, "fix-1") == {:ok, %{open: ["run-1"], ended: nil}}
    assert Open.agent(ctx.parts, "fix-2") == {:ok, %{open: ["run-2"], ended: nil}}
    assert {:ok, %{open: named}} = Open.agent(ctx.parts, "fix-3")
    assert Enum.sort(named) == ["run-3", "run-4"]
    assert Open.agent(ctx.parts, "fix-4") == {:ok, %{open: [], ended: nil}}
  end

  test "an agent's run asked under another name is found by its background command", ctx do
    assert {:ok, _} = here(ctx, "a", "run-app", @here)
    row = fn run, at -> %{task: "b1", run: run, run_at: at} end
    commands = &Map.put(ctx.parts, :commands, fn "fix-1", ms when ms > 0 -> &1 end)
    agent = &Open.agent(commands.(&1), "fix-1")

    assert agent.({:ok, [row.("open", 5)]}) == {:ok, %{open: ["command:b1"], ended: nil}}
    assert agent.({:ok, [row.("over", 5), row.(nil, nil)]}) == {:ok, %{open: [], ended: 5}}
    # Not read for long: it counts from there, so it silences no stall for ever.
    assert agent.({:ok, [row.("unread", 7)]}) == {:ok, %{open: [], ended: 7}}
    assert agent.({:refused, :no_backgrounds}) == {:ok, %{open: [], ended: nil}}
    assert agent.({:unknown, :slow}) == {:unknown, :slow}
  end

  test "a silent part makes an agent's runs unknown, unless another holds an open one", ctx do
    assert {:ok, _} = here(ctx, "a", "fix-1", @here)
    read = fn name -> fn -> Open.agent(ctx.parts, name, timeout: scaled(200)) end end

    assert silent(ctx.parts.follow, read.("fix-1")) == {:ok, %{open: ["run:a"], ended: nil}}
    assert {:unknown, _} = silent(ctx.parts.follow, read.("fix-2"))
  end
end
