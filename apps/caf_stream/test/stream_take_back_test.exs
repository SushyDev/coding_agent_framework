defmodule CodingAgentFramework.StreamTakeBackTest do
  @moduledoc """
  F-891 (`StreamLink.tla`, rules 3 and 5): a spooled line is claimed or taken back, never both.
  The commands are the ones `Stream` runs, on real files in this test's own directory; a plain
  file with its mark stands for an open FIFO, so what a claim wrote can be read afterwards.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Holder, Stream}
  alias CodingAgentFramework.Stream.{Fold, Line, Spool, Table}

  doctest Spool

  @line ~s({"type":"user","uuid":"u1"}\n)
  # Each side must win this often, within this many rounds, or the race was none.
  @wins 25
  @rounds 3_000

  setup do
    dir = test_dir()
    p = Map.new([:rm, :mv, :cat, :sleep], &{&1, program!(&1)})
    pipe = Path.join(dir, "pipe")
    File.write!(pipe <> ".open", "")
    {:ok, %{dir: dir, p: p, spool: Path.join(dir, "u1.json"), pipe: pipe}}
  end

  test "a claim and a take-back that race for one file never both win", ctx do
    wins = race(ctx, %{claim: 0, back: 0}, 1)
    assert wins.claim >= @wins and wins.back >= @wins, "one side hardly won: #{inspect(wins)}"
  end

  test "a claim cut off between its open and its remove writes nothing once the line is back",
       ctx do
    # This `rm` says that the claim has the file open, then waits for the test's word.
    [at, go, rm] = for n <- ~w(at go rm), do: Path.join(ctx.dir, n)
    for fifo <- [at, go], do: {_, 0} = System.cmd(program!(:mkfifo), [fifo])

    script =
      ~s(#!#{program!(:sh)}\necho open > "#{at}"\nread _ < "#{go}"\nexec "#{ctx.p.rm}" "$@"\n)

    File.write!(rm, script)
    File.chmod!(rm, 0o700)

    :ok = Spool.write(ctx.spool, @line)
    claim = Task.async(fn -> sh(Spool.claim(%{ctx.p | rm: rm}, ctx.spool, ctx.pipe, 1)) end)
    assert {"open\n", 0} = System.cmd(program!(:cat), [at])

    assert {"", 0} = sh(Spool.take_back(ctx.p, ctx.spool, :spooled))
    write_pipe!(go, "go\n")
    assert {_, status} = Task.await(claim, scaled(5_000))
    refute status in [0, 9, 10]
    assert written(ctx.pipe) == ""
    # The next claim of the line, as a later read starts it, learns that it is back.
    assert {"", 10} = sh(Spool.claim(ctx.p, ctx.spool, ctx.pipe, 1))
    assert written(ctx.pipe) == ""
  end

  test "a line written again after it was taken back is a new one", ctx do
    :ok = Spool.write(ctx.spool, @line)
    assert {"", 0} = sh(Spool.take_back(ctx.p, ctx.spool, :spooled))
    :ok = Spool.write(ctx.spool, @line)
    assert {"", 0} = sh(Spool.claim(ctx.p, ctx.spool, ctx.pipe, 1))
    assert File.read!(ctx.pipe) == @line
    assert {"", 9} = sh(Spool.take_back(ctx.p, ctx.spool, nil))
  end

  test "a line's file is for this user alone, and a write that failed leaves none", ctx do
    File.write!(ctx.spool <> ".tmp", "a part of a line that a death cut")
    File.chmod!(ctx.spool <> ".tmp", 0o644)
    assert Spool.write(ctx.spool, @line) == :ok
    assert File.read!(ctx.spool) == @line
    assert Bitwise.band(File.stat!(ctx.spool).mode, 0o777) == 0o600

    # A folder of the file's name lets the text be written, and the rename not.
    taken = Path.join(ctx.dir, "u2.json")
    File.mkdir_p!(taken)
    assert {:error, _} = Spool.write(taken, @line)
    refute File.exists?(taken <> ".tmp")
  end

  # Stream.tla: CatBegins with no reader. A pipe holds 64 KiB on Linux: the second line is longer.
  test "a claim whose process is gone breaks at once, and says so", ctx do
    fifo = fifo!(ctx, "in.0")

    for line <- [@line, String.duplicate("x", 250_000)] do
      :ok = Spool.write(ctx.spool, line)
      assert {_, status} = sh(Spool.claim(ctx.p, ctx.spool, fifo, 1))
      refute status in [0, 9, 10, 11]
      refute File.exists?(ctx.spool)
    end
  end

  test "a claim writes a line longer than the pipe to a process that reads it", ctx do
    fifo = fifo!(ctx, "in.0")
    line = String.duplicate("x", 250_000) <> "\n"
    :ok = Spool.write(ctx.spool, line)
    # As the wrapper does: it has the FIFO open before it leaves the mark the claim looks for.
    File.rm!(fifo <> ".open")
    script = ~S(exec 3<>"$1" && : > "$1.open" && exec "$2" -c "$3" <&3)
    args = ["-c", script, "sh", fifo, program!(:head), "#{byte_size(line)}"]
    reader = Task.async(fn -> System.cmd(program!(:sh), args) end)
    assert {"", 0} = sh(Spool.claim(ctx.p, ctx.spool, fifo, 100))
    assert {^line, 0} = Task.await(reader, scaled(5_000))
  end

  test "a claim leaves the line where it is until the FIFO has its mark", ctx do
    fifo = fifo!(ctx, "in.0")
    File.rm!(fifo <> ".open")
    :ok = Spool.write(ctx.spool, @line)
    assert {"", 11} = sh(Spool.claim(ctx.p, ctx.spool, fifo, 2))
    assert File.read!(ctx.spool) == @line
    assert {"", 0} = sh(Spool.take_back(ctx.p, ctx.spool, :spooled))
    assert {"", 10} = sh(Spool.claim(ctx.p, ctx.spool, fifo, 2))
  end

  describe "Stream.take_back/4" do
    setup ctx do
      {:ok, holder} = Holder.new(programs(), ctx.dir, timeout: scaled(5_000))
      {:ok, Map.merge(ctx, %{holder: holder, db: Path.join(ctx.dir, "s.db")})}
    end

    test "takes back a line that is marked or spooled, and says so again", ctx do
      for phase <- [:marked, :spooled] do
        session = "s-#{phase}"
        s = planted(ctx, session, phase)
        assert Stream.take_back(s, session, "u1") == {:ok, :back}
        assert %{messages: %{"u1" => %{state: :undelivered}}, lines: lines} = fold(ctx, session)
        assert lines == %{}

        # The answer was lost with the process that asked, or with `Stream`.
        assert Stream.take_back(s, session, "u1") == {:ok, :back}
        :ok = GenServer.stop(s)
        s = start!(ctx)
        assert Stream.take_back(s, session, "u1") == {:ok, :back}
        :ok = GenServer.stop(s)
      end
    end

    test "a message is passed over once it reads undelivered, and again after a restart", ctx do
      s = planted(ctx, "s1", :marked)
      assert Stream.pass_over(s, "none", "u1") == {:refused, :not_followed}
      assert Stream.pass_over(s, "s1", "u2") == {:refused, :no_message}
      assert Stream.pass_over(s, "s1", "u1") == {:refused, {:message, :writing}}
      assert Stream.take_back(s, "s1", "u1") == {:ok, :back}
      assert Stream.pass_over(s, "s1", "u1") == {:ok, :passed}
      assert Stream.pass_over(s, "s1", "u1") == {:ok, :passed}
      :ok = GenServer.stop(s)
      s = start!(ctx)
      assert Stream.pass_over(s, "s1", "u1") == {:ok, :passed}
      assert Fold.passed?(fold(ctx, "s1"), "u1")
    end

    test "refuses a line that a claim took, and leaves its row to the evidence", ctx do
      s = planted(ctx, "s1", :spooled)
      File.rm!(out(ctx, "s1"))
      assert Stream.take_back(s, "s1", "u1") == {:refused, :claimed}
      assert %{messages: %{"u1" => %{state: :writing}}} = fold(ctx, "s1")
    end

    test "a rename that fails is unknown, and may be asked again", ctx do
      s = planted(ctx, "s1", :spooled)
      folder = Path.dirname(out(ctx, "s1"))
      File.chmod!(folder, 0o500)
      assert {:unknown, {:sh, 1, _}} = Stream.take_back(s, "s1", "u1")
      assert %{messages: %{"u1" => %{state: :writing}}} = fold(ctx, "s1")
      File.chmod!(folder, 0o700)
      assert Stream.take_back(s, "s1", "u1") == {:ok, :back}
    end

    test "takes back a line that the release before spooled", ctx do
      s = planted(ctx, "s1", :spooled, false)
      assert File.exists?(out(ctx, "s1", "u1.json"))
      assert Stream.take_back(s, "s1", "u1") == {:ok, :back}
      assert File.exists?(out(ctx, "s1", "u1.json.back"))
    end

    test "finds the file of the run a message was written to, once its session is resumed", ctx do
      s = planted(ctx, "s1", :spooled)
      {:ok, %{fifo: fifo}} = Stream.follow(s, "s1", "s1", "/none")
      assert Path.basename(fifo) == "in.1"
      assert Stream.take_back(s, "s1", "u1") == {:ok, :back}
      assert File.exists?(out(ctx, "s1") <> ".back")
    end

    test "refuses a message or a session it does not know", ctx do
      s = planted(ctx, "s1", :spooled)
      assert Stream.take_back(s, "s1", "u2") == {:refused, :no_message}
      assert Stream.take_back(s, "s2", "u1") == {:refused, :not_followed}
    end
  end

  defp race(_ctx, wins, round) when round > @rounds, do: wins
  defp race(_ctx, %{claim: c, back: b} = wins, _) when c >= @wins and b >= @wins, do: wins

  defp race(ctx, wins, round) do
    [file, pipe] = for path <- [ctx.spool, ctx.pipe], do: "#{path}.#{round}"
    File.write!(pipe <> ".open", "")
    :ok = Spool.write(file, @line)

    sides = [
      claim: Spool.claim(ctx.p, file, pipe, 1),
      back: Spool.take_back(ctx.p, file, :spooled)
    ]

    # Each side starts first in every other round.
    sides = if rem(round, 2) == 0, do: sides, else: Enum.reverse(sides)

    ran =
      sides
      |> Enum.map(fn {side, command} -> {side, Task.async(fn -> sh(command) end)} end)
      |> Map.new(fn {side, task} -> {side, Task.await(task, scaled(5_000))} end)

    case ran.back do
      {_, 0} ->
        # Taken back: whatever the claim answered, it wrote nothing.
        refute match?({_, status} when status in [0, 9], ran.claim), inspect(ran)
        assert written(pipe) == ""
        assert File.read!(file <> ".back") == @line
        race(ctx, %{wins | back: wins.back + 1}, round + 1)

      {_, 9} ->
        assert {"", 0} = ran.claim
        assert File.read!(pipe) == @line
        race(ctx, %{wins | claim: wins.claim + 1}, round + 1)
    end
  end

  defp fifo!(ctx, name) do
    fifo = Path.join(ctx.dir, name)
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])
    File.write!(fifo <> ".open", "")
    fifo
  end

  # What a claim wrote to the file that stands for the FIFO. Its open alone makes the file.
  defp written(pipe), do: if(File.exists?(pipe), do: File.read!(pipe), else: "")

  defp sh({script, args}),
    do: System.cmd(program!(:sh), ["-c", script, "sh" | args], stderr_to_stdout: true)

  # A Stream started on what one that died left: message u1 marked, or spooled and unclaimed. No
  # process is held, so no read claims it. `marks?` false: the release before left it.
  defp planted(ctx, session, phase, marks? \\ true) do
    s = start!(ctx)
    {:ok, _} = Stream.follow(s, session, session, "/none")
    :ok = GenServer.stop(s)
    {:ok, db} = Table.open(ctx.db)
    %{^session => d} = Table.delegates(db, "test")
    {:ok, line} = Line.encode({:message, "u1", "hi"})
    fold = Fold.mark(%{d.fold | marks: marks?}, {:message, "u1", "hi"}, line, 0)
    fold = if phase == :spooled, do: Fold.phase(fold, "u1", :spooled), else: fold
    if phase == :spooled, do: File.write!(out(ctx, session, Fold.spool(fold, "u1")), line)
    Table.write(db, "test", [{session, %{d | fold: fold}}], nil)
    start!(ctx)
  end

  defp out(ctx, session, file \\ "u1.0.json"),
    do: Path.join([ctx.dir, "streams", session, "out", file])

  defp start!(ctx) do
    {:ok, s} =
      Stream.start_link(programs: programs(), holder: ctx.holder, home: ctx.dir, db: ctx.db)

    s
  end

  # The stored row, as a `Stream` started next would have it.
  defp fold(ctx, session) do
    {:ok, db} = Table.open(ctx.db)
    %{^session => %{fold: fold}} = Table.delegates(db, "test")
    fold
  end
end
