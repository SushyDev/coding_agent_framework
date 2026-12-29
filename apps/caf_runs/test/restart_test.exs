defmodule CodingAgentFramework.RunsRestartTest do
  @moduledoc """
  A waiting wrapper through a stop of the whole node (F-412, `Schedule.tla`'s shape
  `Restart`): the stop's drain answers `retry`, the wrapper asks again under its id with its
  first ask's time, and a new listener and `Scheduler`, on the same port and the same ledger,
  serve it. The real wrapper with `sh`, `curl` and `ps`, a real `Scheduler`, and Bandit on a
  real port.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, except: [await: 1, await: 2, await: 3]

  alias CodingAgentFramework.{Runs, Scheduler, Shell}

  # The whole line a waiting wrapper prints once the drain answers it `retry`.
  @stopping ~r/^caf-run: not granted yet \(stopping\); asking again for up to \d+ s\n/m

  setup do
    dir = test_dir()
    {:ok, runs} = Runs.new(dir, programs(), [%{match: ~r/^make\b/, class: :heavy}])
    # The plug finds the `Scheduler` here: nil while the node is down.
    current = start_supervised!({Agent, fn -> nil end})
    # A secret of this test's own. While the node is down its port is free, and another
    # listener, of this VM or of another suite, may take it; with another secret its answer is
    # a 401, which the wrapper reads as no answer, as from a node that is down (F-592).
    secret = runs_secret()
    {:ok, dir: dir, runs: runs, current: current, secret: secret}
  end

  # The node as the app's tree starts it: the listener, then the `Scheduler` on the ledger in
  # the test's directory. Port 0 the first time, and the wrapper is written for it.
  defp up(ctx, n, port \\ 0) do
    plug =
      {Runs.Plug,
       scheduler: fn -> Agent.get(ctx.current, & &1) end,
       units: fn :heavy, _, _ -> {:ok, %{"slot" => 1}} end,
       secret: ctx.secret}

    bandit = {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: port, startup_log: false}
    server = listen(Supervisor.child_spec(bandit, id: {:listener, n}), port)
    {:ok, {_, bound}} = ThousandIsland.listener_info(server)
    if port == 0, do: :ok = Runs.prepare(ctx.runs, programs(), bound, ctx.secret)

    opts = [db: Path.join(ctx.dir, "leases.db"), host: "ws", resources: %{"slot" => 1}]
    opts = opts ++ [holders: %{"run" => &Runs.states(ctx.runs, &1)}, interval: 50]
    s = start_supervised!(Supervisor.child_spec({Scheduler, opts}, id: {:scheduler, n}))
    :ok = Agent.update(ctx.current, fn _ -> s end)
    {s, bound}
  end

  # The listener. Again on the port it left, the bind is tried until it succeeds, for at most
  # 10 s (F-414's new-5): a stopped listener's socket may close a moment after its supervisor
  # reads it ended, and the bind meanwhile fails `eaddrinuse`.
  defp listen(spec, 0), do: start_supervised!(spec)

  defp listen(spec, _port) do
    {:ok, server} =
      CodingAgentFramework.TestHost.await(fn -> start_supervised(spec) end, scaled(10_000))

    server
  end

  # The stop in the tree's order: `Scheduler.Drain`, then the `Scheduler`, then the listener,
  # once each waiting wrapper has read its `retry` line.
  defp down(ctx, n, s, errs) do
    start_supervised!(Supervisor.child_spec({Scheduler.Drain, scheduler: s}, id: {:drain, n}))
    :ok = stop_supervised({:drain, n})
    for err <- errs, do: {:ok, _} = read_when(err, @stopping)
    :ok = Agent.update(ctx.current, fn _ -> nil end)
    :ok = stop_supervised({:scheduler, n})
    :ok = stop_supervised({:listener, n})
  end

  # A wrapper for `id` running `command`, its errors in `<id>.err`.
  defp wrapper(ctx, id, command, args \\ "") do
    err = Path.join(ctx.dir, id <> ".err")
    w = Runs.wrapper(ctx.runs)
    cmd = ~s('#{w}' #{args} heavy #{id} fix-1 -- '#{command}' 2> '#{err}')

    task =
      Task.async(fn -> Shell.run(host(), program!(:sh), ["-c", cmd], timeout: scaled(40_000)) end)

    {task, err}
  end

  # A run holding the one slot until its gate opens.
  defp held(ctx) do
    gate = Path.join(ctx.dir, "gate")
    {:ok, _} = Shell.run(host(), program!(:mkfifo), [gate], timeout: scaled(5_000))
    {task, _err} = wrapper(ctx, "toolu_h", "echo held > #{gate}.ran; exec cat #{gate}")
    {:ok, _} = read_when(gate <> ".ran", "held")
    {task, gate}
  end

  defp waiting(s, n) do
    await(fn ->
      case Scheduler.waiting(s) do
        %{"slot" => ^n} -> {:ok, n}
        other -> {:none, other}
      end
    end)
  end

  defp granted(s, id),
    do:
      Enum.filter(
        Scheduler.leases(s),
        &(&1.request_id == "run:" <> id and &1.outcome == "granted")
      )

  test "a wrapper waiting through a stop of the node asks again, is granted once, runs once",
       ctx do
    {s1, port} = up(ctx, 1)
    {h, gate} = held(ctx)
    {b, err} = wrapper(ctx, "toolu_b", "echo second")
    {:ok, _} = read_when(err, "caf-run: queued (position 1)\n")

    down(ctx, 1, s1, [err])
    {s2, ^port} = up(ctx, 2, port)
    {:ok, 1} = waiting(s2, 1)

    write_pipe!(gate, "go\n")
    assert {:ok, %{status: 0, output: "go\n"}} = Task.await(h, scaled(40_000))
    assert {:ok, %{status: 0, output: "second\n"}} = Task.await(b, scaled(40_000))

    assert File.read!(err) =~
             ~r/\Acaf-run: queued \(position 1\)\ncaf-run: not granted yet \(stopping\); asking again for up to \d+ s\n\z/

    # One grant for the id, and the drain's refusal row that the wrapper was not ended by.
    assert [_one] = granted(s2, "toolu_b")
    assert [%{reason: "stopping"}] = Enum.filter(Scheduler.leases(s2), &(&1.outcome == "refused"))
  end

  test "two waiting wrappers keep their order through a stop of the node", ctx do
    {s1, port} = up(ctx, 1)
    {h, gate} = held(ctx)
    order = Path.join(ctx.dir, "order")
    {a, a_err} = wrapper(ctx, "toolu_a", "echo a >> #{order}")
    {:ok, _} = read_when(a_err, "caf-run: queued (position 1)\n")
    {b, b_err} = wrapper(ctx, "toolu_b", "echo b >> #{order}")
    {:ok, _} = read_when(b_err, "caf-run: queued (position 2)\n")

    down(ctx, 1, s1, [a_err, b_err])
    {s2, ^port} = up(ctx, 2, port)
    {:ok, 2} = waiting(s2, 2)

    write_pipe!(gate, "go\n")
    assert {:ok, %{status: 0}} = Task.await(h, scaled(40_000))
    assert {:ok, %{status: 0}} = Task.await(a, scaled(40_000))
    assert {:ok, %{status: 0}} = Task.await(b, scaled(40_000))
    assert File.read!(order) == "a\nb\n"
    assert [%{id: first}] = granted(s2, "toolu_a")
    assert [%{id: second}] = granted(s2, "toolu_b")
    assert first < second
  end

  # F-452, `Schedule.tla`'s shape "PlaceStop": a2 took a1's kept place, so it is queued before
  # b, which first asked after a1. Through the stop its `retry` line carries the place's time
  # and count, and it is granted first again.
  test "a wrapper queued in a kept place keeps it through a stop of the node", ctx do
    {s1, port} = up(ctx, 1)
    {h, gate} = held(ctx)
    order = Path.join(ctx.dir, "order")
    place = "--place fix-1.run-42"
    {a1, a1_err} = wrapper(ctx, "toolu_a1", "echo a1 >> #{order}", place <> " --wait 3")
    {:ok, _} = read_when(a1_err, "caf-run: queued (position 1)\n")
    {b, b_err} = wrapper(ctx, "toolu_b", "echo b >> #{order}")
    {:ok, _} = read_when(b_err, "caf-run: queued (position 2)\n")
    assert {:ok, %{status: 75}} = Task.await(a1, scaled(40_000))
    assert File.read!(a1_err) =~ "caf-run: its place is kept until "

    {a2, a2_err} = wrapper(ctx, "toolu_a2", "echo a2 >> #{order}", place)
    {:ok, _} = read_when(a2_err, "caf-run: queued (position 1)\n")

    down(ctx, 1, s1, [b_err, a2_err])
    {s2, ^port} = up(ctx, 2, port)
    {:ok, 2} = waiting(s2, 2)

    write_pipe!(gate, "go\n")
    assert {:ok, %{status: 0}} = Task.await(h, scaled(40_000))
    assert {:ok, %{status: 0}} = Task.await(a2, scaled(40_000))
    assert {:ok, %{status: 0}} = Task.await(b, scaled(40_000))
    assert File.read!(order) == "a2\nb\n"
    assert [%{id: first}] = granted(s2, "toolu_a2")
    assert [%{id: second}] = granted(s2, "toolu_b")
    assert first < second
  end

  test "a wrapper whose wait passes while the node is down ends with its deadline's line",
       ctx do
    {s1, _port} = up(ctx, 1)
    {h, gate} = held(ctx)
    {b, err} = wrapper(ctx, "toolu_b", "echo second", "--wait 6")
    {:ok, _} = read_when(err, "caf-run: queued (position 1)\n")
    down(ctx, 1, s1, [err])

    assert {:ok, %{status: 75, output: ""}} = Task.await(b, scaled(40_000))

    assert File.read!(err) =~
             ~r/\Acaf-run: queued \(position 1\)\ncaf-run: not granted yet \(stopping\); asking again for up to \d s\ncaf-run: not run: the lease was refused \(caller_gone\); its place was not kept \(no --place\); try again after \S+\ncaf-run: waited \d+ s; the last reason: the framework did not answer\n\z/

    write_pipe!(gate, "go\n")
    assert {:ok, %{status: 0}} = Task.await(h, scaled(40_000))
  end

  # A key granted before the stop, its command running, asked again: its grant while its
  # holder holds it, `used` for another process or once it was released; never a second lease.
  test "a key granted before the stop, asked again, answers its grant's state", ctx do
    db = Path.join(ctx.dir, "leases.db")
    work = start_supervised!(Supervisor.child_spec({Agent, fn -> :live end}, id: :work))
    opts = [db: db, host: "ws", resources: %{"slot" => 1}, interval: 50]
    opts = opts ++ [holders: %{"run" => each_key(fn _ -> Agent.get(work, & &1) end)}]

    plug =
      Runs.Plug.init(
        scheduler: fn -> Agent.get(ctx.current, & &1) end,
        secret: ctx.secret,
        units: fn :heavy, _, _ -> {:ok, %{"slot" => 1}} end
      )

    post = fn pid, more ->
      body = "class=heavy&id=toolu_a&agent=fix-1&pid=#{pid}&start=x" <> more

      Plug.Test.conn(:post, "/runs", body)
      |> Plug.Conn.put_req_header("x-caf-secret", ctx.secret)
      |> Runs.Plug.call(plug)
      |> Map.fetch!(:resp_body)
    end

    s1 = start_supervised!(Supervisor.child_spec({Scheduler, opts}, id: :s1))
    :ok = Agent.update(ctx.current, fn _ -> s1 end)
    first = System.os_time(:millisecond)
    assert "granted " <> id = post.("41", "&again=0")
    :ok = stop_supervised(:s1)

    s2 = start_supervised!(Supervisor.child_spec({Scheduler, opts}, id: :s2))
    :ok = Agent.update(ctx.current, fn _ -> s2 end)
    again = "&again=1&first=#{first}"
    assert post.("41", again) == "granted " <> id
    assert post.("43", again) == "refused used -\n"

    Agent.update(work, fn _ -> :ended end)

    {:ok, _} =
      await(fn ->
        case granted(s2, "toolu_a") do
          [%{released_at: at}] when is_integer(at) -> {:ok, at}
          other -> {:none, other}
        end
      end)

    assert post.("41", again) == "refused used -\n"
    assert [_one] = granted(s2, "toolu_a")
  end

  defp await(fun), do: CodingAgentFramework.TestHost.await(fun, scaled(20_000))
end
