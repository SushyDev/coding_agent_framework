defmodule CodingAgentFramework.StartCueTest do
  # A writer that starts after the `Tracker` can die after a row's write and before its cue
  # (F-905, `model/tla/TrackerCue.tla`). Its next start cues its topic once, with no ids, and the
  # view then shows the row. One whole tree in this test VM, under its own home.
  use ExUnit.Case, async: false

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Config, Cues, Delegates, HeadlessStandIn, Jobs}
  alias CodingAgentFramework.{Reader, Scheduler, Store, Tmux, Tracker}
  alias CodingAgentFramework.Store.Places

  setup do
    dir = test_dir()
    home = Path.join(dir, "home")

    {:ok, c} =
      Config.new(
        home: home,
        instance: "start-cue-#{System.unique_integer([:positive])}",
        programs: programs().paths,
        accounts: ["work"],
        ports: %{intake: free_port(), mcp: free_port()},
        claude: HeadlessStandIn.write!(dir, :on_message),
        env: %{home: dir, path: "/nonexistent", term: "xterm-256color", lang: "C.UTF-8"},
        user: user(),
        interval: 200,
        restarts: %{max_restarts: 10, max_seconds: 5},
        undeclared_cues: :raise,
        pressure: calm_pressure(dir)
      )

    File.mkdir_p!(home)
    {:ok, server} = CodingAgentFramework.server(c)
    on_exit(fn -> Tmux.kill_server(server) end)
    %{c: c, host: c.workstation}
  end

  test "a row whose writer died before its cue is shown by the writer's next start", ctx do
    sup = start_supervised!({CodingAgentFramework, ctx.c})
    %{tracker: tracker, cues: cues} = CodingAgentFramework.parts(sup)
    writers = writers(ctx)
    topics = for {_, w} <- writers, do: w.topic
    test = self()

    spawn_link(fn ->
      send(test, {:subscribed, CodingAgentFramework.subscribe(ctx.c.instance, topics)})
      relay(test)
    end)

    assert_receive {:subscribed, {:ok, _}}
    :ok = up(sup, writers)
    ready(fn -> match?({:ok, _}, Tracker.view(tracker)) end)

    # The last part first: a part's restart restarts every part after it.
    for part <- [:jobs, :delegates, :scheduler] do
      %{topic: topic, kind: kind, write: write} = writers[part]
      _earlier = cued(cues, topic)

      # The write as a writer that dies right after it leaves it: no cue follows.
      id = write.()
      refute id in shown(tracker, kind)

      old = CodingAgentFramework.parts(sup)[part]
      ref = Process.monitor(old)
      Process.exit(old, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :killed}
      ready(fn -> CodingAgentFramework.parts(sup)[part] not in [old, :restarting, :undefined] end)
      :ok = up(sup, writers)
      seen = cued(cues, topic)

      # One whole read for the start, whatever the table holds, and no cue named the row.
      assert [_once] = Enum.reject(seen, &is_map_key(&1, :ids))
      refute Enum.any?(seen, &(id in (&1[:ids] || [])))
      ready(fn -> id in shown(tracker, kind) end)
      assert CodingAgentFramework.parts(sup).tracker == tracker
    end
  end

  # What one start's whole read costs the `Tracker`, on tables of a live host's size.
  @tag :measure
  test "a whole read of each writer's table", ctx do
    for {part, w} <- writers(ctx) do
      Store.transaction(w.db, fn -> for _ <- 1..w.size, do: w.write.() end)
      read = fn -> {:ok, _} = Reader.source_read(w.meta, w.db, [host: ctx.host], :all) end
      us = Enum.sort(for _ <- 1..21, do: read |> :timer.tc() |> elem(0))
      IO.puts("#{part}, #{w.size} rows: median #{Enum.at(us, 10)} µs")
    end
  end

  # Each writer's table, with a `write` of one row that asks nothing of the writer.
  defp writers(%{c: c, host: host}) do
    caf = Config.path(c, Places.caf_db())
    jobs_path = Config.path(c, Places.db(:jobs))
    File.mkdir_p!(Path.dirname(jobs_path))
    {:ok, jobs} = Jobs.Table.open(jobs_path)
    {:ok, leases} = Scheduler.Table.open(caf)
    {:ok, delegates} = Delegates.Table.open(caf)
    n = fn -> System.unique_integer([:positive, :monotonic]) end

    job = fn ->
      id = "job-#{n.()}"
      row = %{id: id, host: host, project: "p", name: "w", state: "exited", late: "told"}
      :ok = Jobs.Table.put(jobs, row)
      id
    end

    lease = fn ->
      req = %{id: "r#{n.()}", class: :heavy, module: "m", units: %{"slot" => 1}, asked_at: 1}
      Scheduler.Table.refuse(leases, req, :deadline, nil, 1).id
    end

    delegate = fn ->
      row = [host: host, name: "d#{n.()}", branch: "b", model: "m", brief_uuid: "u"]
      row = row ++ [status: "refused", resumes: 0, report: "none", called_at: 1, deadline: 1]

      [[id]] =
        Store.insert(
          delegates,
          "delegates",
          row ++ [created_at: 1, updated_at: 1],
          "RETURNING id"
        )

      id
    end

    %{
      jobs: %{
        topic: "jobs",
        kind: :jobs,
        write: job,
        db: jobs,
        meta: Jobs.Table.meta(),
        size: 10_000
      },
      scheduler: %{
        topic: "scheduler:#{host}",
        kind: :leases,
        write: lease,
        db: leases,
        meta: Scheduler.Table.meta(),
        size: 10_000
      },
      delegates: %{
        topic: "delegates:#{host}",
        kind: :delegates,
        write: delegate,
        db: delegates,
        meta: Delegates.Table.meta(),
        size: 5_000
      }
    }
  end

  # Each writer is up and done with its start: it answers only after its `handle_continue`.
  defp up(sup, writers) do
    parts = CodingAgentFramework.parts(sup)
    for {part, _} <- writers, do: :sys.get_state(parts[part], scaled(30_000))
    :ok
  end

  defp ready(done?),
    do: {:ok, _} = await(fn -> if done?.(), do: {:ok, :done}, else: {:not_yet, :waiting} end)

  # Every cue of `topic` since the last call. `Cues` keeps one sender's order, and the writer has
  # answered, so its cues are before this mark.
  defp cued(cues, topic) do
    mark = make_ref()
    Cues.cue(cues, %{topic: topic, ids: [], mark: mark})
    until(topic, mark)
  end

  defp until(topic, mark) do
    receive do
      {:cue, %{mark: ^mark}} -> []
      {:cue, %{topic: ^topic} = cue} -> [cue | until(topic, mark)]
      {:cue, _other} -> until(topic, mark)
    after
      10_000 -> flunk("the mark on #{topic} never came")
    end
  end

  defp shown(tracker, kind) do
    {:ok, view} = Tracker.view(tracker)
    for {_scope, state} <- view, %{key: {_, id}} <- state[kind] || [], do: id
  end

  defp relay(test) do
    receive do
      {:caf_cue, cue} -> send(test, {:cue, cue})
    end

    relay(test)
  end
end
