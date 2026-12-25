defmodule CodingAgentFramework.Runs.KeptCancelTest do
  # F-879, the facts: these tests show what a stopped wrapper leaves behind today, on a stand-in
  # listener that takes the cancel's ask and gives it no answer. They assert the fault as it is.
  # The unit that builds `KeptCancel.tla` turns them around: a mark is there before the ask.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Runs, Shell}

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
         thousand_island_options: [shutdown_timeout: 100]}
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
    %{dir: dir, err: err, task: task, pgid: pgid, before: files(dir)}
  end

  defp signal(c, name) do
    args = [name, "--", "-" <> c.pgid]
    assert {:ok, %{status: 0}} = Shell.run(host(), program!(:kill), args, timeout: 5_000)
  end

  defp files(dir), do: dir |> Path.join("**") |> Path.wildcard(match_dot: true) |> Enum.sort()

  test "a KILL while the cancel's one ask waits leaves nothing of the cancel" do
    c = started(:silent)
    signal(c, "-TERM")
    assert_receive {:cancel, cancel}, scaled(10_000)
    assert %{"cancel" => "run-t1", "agent" => "fix-1"} = cancel
    # The ask does not say which wrapper asks: its pid and start time are not in it.
    assert Map.keys(cancel) == ["agent", "cancel"]
    signal(c, "-KILL")

    assert {:ok, %{status: 137}} = Task.await(c.task, scaled(30_000))
    # No `caf-run: interrupted` line, as in the log of the run that was seen, and no file.
    assert File.read!(c.err) == "caf-run: started on box\n"
    assert files(c.dir) == c.before
  end

  test "a cancel that gets no answer is asked once, and only the wrapper's own line knows it" do
    c = started(:empty)
    signal(c, "-TERM")
    assert_receive {:cancel, _}, scaled(10_000)

    assert {:ok, %{status: 143}} = Task.await(c.task, scaled(30_000))

    assert File.read!(c.err) ==
             "caf-run: started on box\ncaf-run: interrupted; unknown no_answer\n"

    # The wrapper has ended, so an ask it had made again would be here by now.
    refute_received {:cancel, _}
    assert files(c.dir) == c.before
  end
end
