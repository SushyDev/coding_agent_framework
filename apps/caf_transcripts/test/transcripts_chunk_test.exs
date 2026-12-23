defmodule CodingAgentFramework.TranscriptsChunkTest do
  # F-834 (`model/tla/TurnPlace.tla`): a transcript read in chunks from a stored place, in the
  # caller's process. Each chunk is whole lines; its place's seam shows the file is the same.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Transcripts

  @start %{offset: 0, seam: ""}

  setup do
    dir = test_dir()
    path = Path.join(dir, "s1.jsonl")
    opts = [programs: programs(host()), accounts: ["a"], db: Path.join(dir, "t.db")]
    t = start_supervised!({Transcripts, opts})
    %{t: t, path: path, dir: dir}
  end

  defp line(n, size \\ 20), do: String.duplicate(Integer.to_string(rem(n, 10)), size - 1) <> "\n"

  # Every chunk from `place` until the file's end: the bytes taken, each chunk's own.
  defp chunks(ctx, place, max, acc \\ []) do
    {:ok, c} = Transcripts.chunk(ctx.t, ctx.path, place, max: max)
    acc = [c | acc]
    if c.at_end, do: Enum.reverse(acc), else: chunks(ctx, %{offset: c.to, seam: c.seam}, max, acc)
  end

  test "chunks take whole lines, and the line a chunk's end cuts starts the next", ctx do
    lines = for n <- 1..5, do: line(n)
    File.write!(ctx.path, lines)

    # 50 bytes hold two lines of 20 and cut the third.
    all = chunks(ctx, @start, 50)
    assert Enum.map(all, &byte_size(&1.bytes)) == [40, 40, 20]
    assert Enum.map_join(all, & &1.bytes) == IO.iodata_to_binary(lines)
    assert Enum.map(all, & &1.from) == [0, 40, 80]
    assert List.last(all).to == 100
    # The first seam is all it read; then the last 64 bytes, across chunks.
    assert Enum.map(all, &byte_size(&1.seam)) == [40, 64, 64]
    refute Enum.any?(all, & &1.rewritten)
  end

  test "a seam is at most 64 bytes, and a short chunk keeps the old seam's end", ctx do
    File.write!(ctx.path, [line(1, 100), line(2, 3)])
    {:ok, one} = Transcripts.chunk(ctx.t, ctx.path, @start, max: 100)
    assert one.to == 100 and one.seam == String.duplicate("1", 63) <> "\n"

    {:ok, two} = Transcripts.chunk(ctx.t, ctx.path, %{offset: 100, seam: one.seam}, max: 100)
    assert two.bytes == "22\n" and two.at_end
    assert two.seam == String.duplicate("1", 60) <> "\n22\n"
  end

  test "a line longer than the chunk is read whole, by itself", ctx do
    File.write!(ctx.path, [line(1, 500), line(2)])
    {:ok, c} = Transcripts.chunk(ctx.t, ctx.path, @start, max: 50)
    assert c.bytes == line(1, 500) and c.to == 500 and not c.at_end

    {:ok, c} = Transcripts.chunk(ctx.t, ctx.path, %{offset: c.to, seam: c.seam}, max: 50)
    assert c.bytes == line(2) and c.at_end
  end

  test "a last line with no newline yet is not taken, until it ends", ctx do
    File.write!(ctx.path, [line(1), "{\"half"])
    {:ok, c} = Transcripts.chunk(ctx.t, ctx.path, @start, max: 50)
    assert c.bytes == line(1) and c.at_end

    place = %{offset: c.to, seam: c.seam}

    assert {:ok, %{bytes: "", to: 20, at_end: true}} =
             Transcripts.chunk(ctx.t, ctx.path, place, max: 50)

    # Longer than the chunk, and still not ended: nothing whole.
    File.write!(ctx.path, String.duplicate("x", 100), [:append])

    assert {:ok, %{bytes: "", to: 20, at_end: true}} =
             Transcripts.chunk(ctx.t, ctx.path, place, max: 50)

    File.write!(ctx.path, "\n", [:append])
    {:ok, c} = Transcripts.chunk(ctx.t, ctx.path, place, max: 50)
    assert c.bytes == "{\"half" <> String.duplicate("x", 100) <> "\n" and c.to == 127
  end

  test "a file rewritten under the place is read again from byte 0", ctx do
    File.write!(ctx.path, [line(1), line(2), line(3)])
    {:ok, c} = Transcripts.chunk(ctx.t, ctx.path, @start, max: 40)
    place = %{offset: c.to, seam: c.seam}

    # The same size, other bytes before the place.
    File.write!(ctx.path, [line(4), line(5), line(6)])

    assert {:ok, %{from: 0, bytes: bytes, rewritten: true}} =
             Transcripts.chunk(ctx.t, ctx.path, place, max: 40)

    assert bytes == line(4) <> line(5)

    # Shorter than the place.
    File.write!(ctx.path, line(7))

    assert {:ok, %{from: 0, bytes: bytes, rewritten: true, at_end: true}} =
             Transcripts.chunk(ctx.t, ctx.path, place, max: 40)

    assert bytes == line(7)
  end

  test "it reads in its caller while the reader is held, and refuses what it cannot", ctx do
    File.write!(ctx.path, line(1))
    :ok = :sys.suspend(ctx.t)
    assert {:ok, %{bytes: bytes}} = Transcripts.chunk(ctx.t, ctx.path, @start, max: 40)
    assert bytes == line(1)

    gone = Path.join(ctx.dir, "none.jsonl")
    assert {:refused, :no_file} = Transcripts.chunk(ctx.t, gone, @start, max: 40)

    assert {:unknown, {:timeout, 0}} =
             Transcripts.chunk(ctx.t, ctx.path, @start, max: 40, timeout: 0)

    assert {:refused, {:bad, :max}} = Transcripts.chunk(ctx.t, ctx.path, @start, [])

    assert {:refused, {:bad, :seam}} =
             Transcripts.chunk(ctx.t, ctx.path, %{offset: 5, seam: ""}, max: 9)

    seam = String.duplicate("x", 65)
    place = %{offset: 100, seam: seam}
    assert {:refused, {:bad, :seam}} = Transcripts.chunk(ctx.t, ctx.path, place, max: 9)

    :ok = :sys.resume(ctx.t)
    stop_supervised!(Transcripts)
    assert {:refused, :no_transcripts} = Transcripts.chunk(ctx.t, ctx.path, @start, max: 40)
  end
end
