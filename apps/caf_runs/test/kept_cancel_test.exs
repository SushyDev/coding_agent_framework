defmodule CodingAgentFramework.Runs.KeptCancelTest do
  # F-879, `KeptCancel.tla`: a stopped wrapper marks its run's cancel before it asks, so the
  # cancel is taken however the ask ends. The wrapper runs against a stand-in listener that takes
  # the ask and gives it no answer; `Runs.Follow` runs on a stand-in `Jobs` that tells the test
  # each request. `remote_follow_cut_test.exs` has both on a real job.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Runs, Shell, Store}
  alias CodingAgentFramework.Runs.{Follow, Table}
  alias CodingAgentFramework.Store.Places

  defmodule StandIn do
    # Starts a followed run and holds its stream. It tells the test of each cancel ask, and
    # holds that ask too (`:silent`) or ends it with nothing said (`:empty`).
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {test, cancel}) do
      {:ok, body, conn} = read_body(conn)
      fields = URI.decode_query(body)

      cond do
        fields["cancel"] == nil ->
          conn = send_chunked(conn, 200)
          {:ok, conn} = chunk(conn, "started on box\nfollowed\n")
          send(test, {:asked, fields})
          hold(conn)

        cancel == :silent ->
          send(test, {:cancel, fields})
          hold(conn)

        cancel == :empty ->
          send(test, {:cancel, fields})
          send_resp(conn, 200, "")
      end
    end

    # The listener's own stop ends this process at the test's end.
    defp hold(conn) do
      receive do
        :never -> conn
      end
    end
  end

  defmodule FakeJobs do
    # `Jobs` for one run whose job is `job`, or none: a cancel makes it read canceled, unless it
    # is `lost`. It knows no other job.
    @moduledoc false
    use GenServer

    def start_link({test, job}), do: GenServer.start_link(__MODULE__, {test, job})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:cancel, id}, _from, {test, job}) do
      send(test, {:jobs_cancel, id})

      case job do
        %{state: "running"} -> {:reply, {:ok, :asked}, {test, %{job | state: "canceled"}}}
        _ -> {:reply, {:ok, :ended}, {test, job}}
      end
    end

    def handle_call({:of_run, _}, _from, {_, job} = s), do: {:reply, List.wrap(job), s}

    def handle_call({:result, _}, _from, {_, %{state: "canceled"} = job} = s),
      do: {:reply, {:ok, job}, s}

    def handle_call({:result, _}, _from, s), do: {:reply, {:ok, :none}, s}
    def handle_call({:get, _}, _from, s), do: {:reply, nil, s}
    def handle_call(_other, _from, s), do: {:reply, {:unknown, :stand_in}, s}
  end

  # The wrapper in a process group of its own, as a person's tool runs it.
  defp started(cancel) do
    dir = test_dir()
    plug = {StandIn, {self(), cancel}}

    server =
      start_supervised!(
        {Bandit,
         plug: plug,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: scaled(100)]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    heavy = [%{match: ~r/^: pinned\b/, class: :heavy, host: "box"}]
    {:ok, runs} = Runs.new(Path.join(dir, "runs"), programs(), heavy)
    :ok = Runs.prepare(runs, programs(), port, runs_secret())

    err = Path.join(dir, "err")
    group = Path.join(dir, "group")
    line = "'#{Runs.wrapper(runs)}' --host box heavy t1 fix-1 -- ': pinned' 2> '#{err}'"
    sh = "cd '#{dir}' || exit 1; set -m; #{line} & echo $! > '#{group}'; wait $!"

    task =
      Task.async(fn ->
        Shell.run(host(), program!(:bash), ["-c", sh], timeout: scaled(60_000))
      end)

    assert_receive {:asked, asked}, scaled(30_000)
    {:ok, _} = read_when(err, "caf-run: started on box\n", scaled(10_000))
    pgid = asked["pid"]
    {:ok, _} = read_when(group, pgid <> "\n", scaled(5_000))
    {:ok, caller} = Runs.caller(pgid, asked["start"])
    %{dir: dir, err: err, task: task, pgid: pgid, asked: asked, runs: runs, caller: caller}
  end

  # `times` signals come from one `kill`: the wrapper may end before a second program has started.
  defp signal(c, name, times \\ 1) do
    args = [name, "--"] ++ List.duplicate("-" <> c.pgid, times)
    assert {:ok, %{status: 0}} = Shell.run(host(), program!(:kill), args, timeout: scaled(5_000))
  end

  defp marks(cancels), do: cancels |> File.ls!() |> Enum.map(&Runs.mark/1)

  test "the mark is there before the cancel's ask, and a KILL then loses nothing" do
    c = started(:silent)
    cancels = Runs.cancels(c.runs)
    assert File.stat!(cancels).mode |> Bitwise.band(0o777) == 0o700
    assert File.ls!(cancels) == []

    signal(c, "-TERM")
    assert_receive {:cancel, cancel}, scaled(10_000)
    assert marks(cancels) == [{:ok, "run-t1", c.caller}]

    # The ask says which wrapper asks, by the pid and start time of its run's ask.
    assert %{"cancel" => "run-t1", "agent" => "fix-1"} = cancel
    assert Map.take(cancel, ["pid", "start"]) == Map.take(c.asked, ["pid", "start"])

    # A second TERM does not end the ask, nor the mark: a stop that begins again sends one (F-888).
    signal(c, "-TERM")
    signal(c, "-KILL")
    assert {:ok, %{status: 137}} = Task.await(c.task, scaled(30_000))
    assert File.read!(c.err) == "caf-run: started on box\n"
    assert marks(cancels) == [{:ok, "run-t1", c.caller}]

    # The framework takes it once it reads the marks.
    follow = follow(c.dir, job("running"), cancels: cancels)
    assert {:ok, %{cancel: "wrapper"}} = Follow.ask(follow, run("run-t1", c.caller))

    # Its job may have been read canceled by now, which ends its row.
    assert {:ok, [%{id: "run-t1", said: :canceled} = called]} =
             Follow.called(follow, [c.caller, "1 none"])

    assert called.caller == c.caller and called.state in ~w(queued ended)

    assert_receive {:told, %{run: "run-t1", line: "ended unknown canceled"}}, scaled(10_000)
    assert_received {:jobs_cancel, "run-t1"}
    assert File.ls!(cancels) == []
  end

  # F-888, `ScriptCut.tla`'s Mark: by the caller alone, once, and no cancel.
  test "a cut marks the runs of its callers, all or none, and cancels nothing" do
    dir = test_dir()
    follow = follow(dir, job("running"), [])

    for {id, caller} <- [{"run-t1", "41 x"}, {"run-t2", "42 x"}, {"run-t3", "43 x"}],
        do: {:ok, %{cut_at: nil}} = Follow.ask(follow, run(id, caller))

    assert :ok = Follow.ended(follow, "run-t2", "ended", "ended exit 0")

    # One that ended first may have told its end, so its command goes on, with no run marked.
    ended = {:refused, {:ended, ["run-t2"]}}
    assert Follow.mark_cut(follow, ["41 x", "42 x"]) == ended
    for id <- ["run-t1", "run-t2"], do: {:ok, %{cut_at: nil}} = Follow.row(follow, id)

    assert :ok = Follow.mark_cut(follow, ["41 x", "9 none"])

    assert {:ok, %{cut_at: at, cancel: nil, state: "queued"} = first} =
             Follow.row(follow, "run-t1")

    assert is_integer(at)
    assert {:ok, %{cut_at: nil}} = Follow.row(follow, "run-t3")

    # Asked again, as after a mark with no answer: the first one stays, also past the run's end.
    assert :ok = Follow.mark_cut(follow, ["41 x"])
    assert Follow.row(follow, "run-t1") == {:ok, first}
    assert :ok = Follow.ended(follow, "run-t1", "ended", "ended exit 0")
    assert :ok = Follow.mark_cut(follow, ["41 x"])
    assert {:ok, %{cut_at: ^at, state: "ended"}} = Follow.row(follow, "run-t1")
    refute_received {:jobs_cancel, _}
  end

  # F-924, `ScriptCut.tla`'s Mark: from a request to the read that its job started.
  test "a run whose last request is not sent is not marked, and neither is the one beside it" do
    # Its own reads of the rows stay out of this test.
    follow = follow(test_dir(), job("running"), interval: 600_000)
    for id <- ["run-t1", "run-t2"], do: {:ok, _} = Follow.ask(follow, run(id, "41 x"))
    spec = spec()

    states = fn ->
      {:ok, called} = Follow.called(follow, ["41 x"])
      Map.new(called, &{&1.id, &1.state})
    end

    for id <- ["run-t1", "run-t2"] do
      :ok = Follow.job(follow, id, id <> "-1", spec)
      :ok = Follow.sent(follow, id, id <> "-1", 1)
    end

    assert states.() == %{"run-t1" => "sent", "run-t2" => "sent"}

    # Its job was lost, and it asks for a host again.
    :ok = Follow.job(follow, "run-t1", "run-t1-2", spec)
    assert states.() == %{"run-t1" => "queued", "run-t2" => "sent"}
    assert Follow.mark_cut(follow, ["41 x"]) == {:refused, {:queued, ["run-t1"]}}
    for id <- ["run-t1", "run-t2"], do: {:ok, %{cut_at: nil}} = Follow.row(follow, id)

    :ok = Follow.sent(follow, "run-t1", "run-t1-2", 2)
    assert states.() == %{"run-t1" => "sent", "run-t2" => "sent"}
    assert :ok = Follow.mark_cut(follow, ["41 x"])

    # A request after the mark takes nothing back: the same mark is asked again after a restart.
    :ok = Follow.job(follow, "run-t1", "run-t1-3", spec)
    assert :ok = Follow.mark_cut(follow, ["41 x"])
  end

  test "a mark that fails between two runs of one command marks neither" do
    dir = test_dir()
    follow = follow(dir, job("running"), [])
    for id <- ["run-t1", "run-t2"], do: {:ok, _} = Follow.ask(follow, run(id, "41 x"))
    {:ok, db} = Table.open(Path.join([dir, "follow", Places.file(:runs)]))
    marks = fn -> for row <- Table.all(db), do: row.cut_at end

    # The second mark fails, whichever run it is of.
    Store.query(
      db,
      "CREATE TRIGGER second BEFORE INSERT ON runs WHEN NEW.cut_at IS NOT NULL AND " <>
        "EXISTS (SELECT 1 FROM runs WHERE cut_at IS NOT NULL) " <>
        "BEGIN SELECT RAISE(ABORT, 'no second mark'); END",
      []
    )

    CodingAgentFramework.TestLog.capture_log(fn ->
      assert {:unknown, {:exit, _}} = Follow.mark_cut(follow, ["41 x"])
      stop_supervised!(:follow)
    end)

    assert marks.() == [nil, nil]

    Store.query(db, "DROP TRIGGER second", [])
    follow = follow(dir, job("running"), [], :again)
    assert :ok = Follow.mark_cut(follow, ["41 x"])
    assert [at, other] = marks.()
    assert is_integer(at) and is_integer(other)
    Exqlite.Sqlite3.close(db)
  end

  test "a cancel that gets no answer is asked once, says so, and its mark stays" do
    c = started(:empty)
    signal(c, "-TERM")
    assert_receive {:cancel, _}, scaled(10_000)

    assert {:ok, %{status: 143}} = Task.await(c.task, scaled(30_000))

    assert File.read!(c.err) ==
             "caf-run: started on box\ncaf-run: interrupted; unknown no_answer\n"

    # The wrapper has ended, so an ask it had made again would be here by now.
    refute_received {:cancel, _}
    assert marks(Runs.cancels(c.runs)) == [{:ok, "run-t1", c.caller}]
  end

  test "two TERMs in a row still make the mark and the ask" do
    c = started(:empty)
    signal(c, "-TERM", 2)
    assert_receive {:cancel, %{"cancel" => "run-t1"}}, scaled(10_000)
    assert {:ok, %{status: 143}} = Task.await(c.task, scaled(30_000))
    assert marks(Runs.cancels(c.runs)) == [{:ok, "run-t1", c.caller}]
  end

  test "a mark that cannot be made is said, and the cancel is still asked" do
    c = started(:empty)
    File.rmdir!(Runs.cancels(c.runs))
    signal(c, "-INT")
    assert_receive {:cancel, %{"cancel" => "run-t1"}}, scaled(10_000)
    assert {:ok, %{status: 130}} = Task.await(c.task, scaled(30_000))

    assert File.read!(c.err) ==
             "caf-run: started on box\ncaf-run: interrupted; not marked; unknown no_answer\n"
  end

  # The follow alone, over marks this test makes.

  @caller "4242 Thu Nov 19 01:00:00 2026"
  @other "4243 Thu Nov 19 01:00:00 2026"

  defp follow(dir, job, opts, id \\ :follow) do
    me = self()

    tell = fn told ->
      send(me, {:told, told})
      :ok
    end

    jobs = start_supervised!({FakeJobs, {me, job}}, id: {id, :jobs})
    opts = Keyword.merge([dir: Path.join(dir, "follow"), jobs: jobs, tell: tell], opts)
    start_supervised!({Follow, opts}, id: id)
  end

  defp job(state),
    do: %{id: "run-t1", state: state, code: nil, lease: 7, host: "box", stale: nil}

  defp run(id, caller, more \\ %{}) do
    run = %{id: id, agent: "typed", key: nil, class: :heavy, command: "mix test"}
    Map.merge(Map.put(run, :caller, caller), more)
  end

  defp spec, do: %{where: %{host: "box"}, worktree: "/w", argv: ["mix", "test"], opts: []}

  defp mark(dir, id, caller) do
    cancels = Path.join(dir, "cancels")
    File.mkdir_p!(cancels)
    [pid, start] = String.split(caller, " ", parts: 2)
    path = Path.join(cancels, "#{id}.#{pid}.#{start}")
    File.touch!(path)
    path
  end

  test "a mark made while the framework was down is taken at its start, on the row first" do
    dir = test_dir()
    opts = [cancels: Path.join(dir, "cancels"), interval: 60_000]
    follow = follow(dir, nil, opts, :first)
    {:ok, %{cancel: nil}} = Follow.ask(follow, run("run-t1", @caller))
    :ok = Follow.job(follow, "run-t1", "run-t1", spec())
    :ok = Follow.sent(follow, "run-t1", "run-t1", 7)
    :ok = stop_supervised(:first)

    path = mark(dir, "t1", @caller)
    follow = follow(dir, job("running"), opts, :second)
    assert_receive {:told, %{run: "run-t1", line: "ended unknown canceled"}}, scaled(10_000)
    assert_received {:jobs_cancel, "run-t1"}
    refute File.exists?(path)
    assert {:ok, %{state: "ended", cancel: "wrapper"}} = Follow.row(follow, "run-t1")
  end

  test "a mark of another wrapper under the same id cancels nothing, and goes by its age" do
    dir = test_dir()
    opts = [cancels: Path.join(dir, "cancels"), interval: 60_000, mark_age: 60_000]
    follow = follow(dir, job("running"), opts)
    {:ok, _} = Follow.ask(follow, run("run-t1", @caller))
    path = mark(dir, "t1", @other)
    old = mark(dir, "t2", @other)
    File.touch!(old, System.os_time(:second) - 120)

    # Its ask reads the marks, and is not the run's caller either.
    assert Follow.cancel(follow, "run-t1", {:caller, @other}) == {:refused, :not_yours}
    assert {:ok, %{state: "queued", cancel: nil}} = Follow.row(follow, "run-t1")
    assert File.exists?(path)
    refute File.exists?(old)
    refute_received {:jobs_cancel, _}
  end

  test "a mark read before its run's row waits for it, and that run sends no job" do
    dir = test_dir()
    follow = follow(dir, nil, cancels: Path.join(dir, "cancels"), interval: 60_000)
    path = mark(dir, "t1", @caller)
    assert Follow.cancel(follow, "run-t1", {:caller, @caller}) == {:ok, :marked}
    assert File.exists?(path)
    assert Follow.cancel(follow, "run-t3", {:caller, @caller}) == {:refused, {:no_run, "run-t3"}}

    assert {:ok, %{cancel: "wrapper"}} = Follow.ask(follow, run("run-t1", @caller))
    refute File.exists?(path)
    assert Follow.job(follow, "run-t1", "run-t1", spec()) == {:refused, :canceled}
    assert_receive {:told, %{run: "run-t1", line: "ended unknown canceled"}}, scaled(10_000)
  end

  test "a canceled run whose job is lost is not run again, though its kind is safe to repeat" do
    dir = test_dir()
    follow = follow(dir, job("lost"), interval: 60_000, grace: 1, safe: fn _, _ -> true end)
    {:ok, _} = Follow.ask(follow, run("run-t1", @caller))
    :ok = Follow.job(follow, "run-t1", "run-t1", spec())
    :ok = Follow.sent(follow, "run-t1", "run-t1", 7)
    assert {:ok, :kept, %{job: "run-t1"}} = Follow.cancel(follow, "run-t1", :owner)
    assert_receive {:told, %{what: what, line: line}}, scaled(10_000)
    assert {what, line} == {:ended, "ended unknown canceled"}
    assert {:ok, %{cancel: "owner", reruns: 0}} = Follow.row(follow, "run-t1")

    # Asked again it answers its end, and changes nothing.
    assert {:ok, :ended, %{line: ^line}} = Follow.cancel(follow, "run-t1", :owner)
  end

  test "a wrapper from before F-879 is taken by its agent's name for one more release" do
    dir = test_dir()
    follow = follow(dir, job("running"), interval: 60_000)
    {:ok, _} = Follow.ask(follow, run("run-t1", @caller))
    secret = runs_secret()

    plug =
      Runs.Plug.init(
        scheduler: fn -> nil end,
        units: fn _, _, _ -> {:ok, %{}} end,
        secret: secret,
        follow: fn -> follow end
      )

    ask = fn fields ->
      Plug.Test.conn(:post, "/runs", URI.encode_query(fields))
      |> Plug.Conn.put_req_header("x-caf-secret", secret)
      |> Runs.Plug.call(plug)
      |> Map.fetch!(:resp_body)
    end

    # With a pid and a start time the name proves nothing, and one alone is out of shape.
    named = %{"cancel" => "run-t1", "agent" => "typed"}
    theirs = Map.merge(named, %{"pid" => "4243", "start" => "Thu Nov 19 01:00:00 2026"})
    assert ask.(theirs) == "refused not_yours -\n"
    assert ask.(Map.put(named, "pid", "4242")) == "refused bad_cancel -\n"
    assert ask.(%{named | "agent" => "fix-2"}) == "refused not_yours -\n"
    assert {:ok, %{cancel: nil}} = Follow.row(follow, "run-t1")

    assert ask.(named) == "cancel asked run-t1\n"
    assert {:ok, %{cancel: "wrapper"}} = Follow.row(follow, "run-t1")
  end

  test "an owner not read is set by the same wrapper's next ask, and a proven one stays" do
    follow = follow(test_dir(), nil, interval: 60_000)
    ask = fn caller, owner -> Follow.ask(follow, run("run-t1", caller, %{owner: owner})) end
    assert {:ok, %{owner: "?"}} = ask.(@caller, "?")
    assert {:ok, %{owner: "fix-1"}} = ask.(@caller, "fix-1")
    assert {:ok, %{owner: "fix-1"}} = ask.(@caller, "fix-2")

    # Another wrapper takes neither the open row nor its owner; an ended one gives way.
    assert ask.(@other, "fix-2") == {:refused, :run_exists}
    :ok = Follow.ended(follow, "run-t1", "refused", "refused copy_busy -")
    assert {:ok, %{owner: "fix-2", state: "queued", line: nil}} = ask.(@other, "fix-2")
  end
end
