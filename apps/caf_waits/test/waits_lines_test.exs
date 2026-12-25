defmodule CodingAgentFramework.WaitsLinesTest do
  # The kind `line` on real files (F-888).
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Waits.Lines

  doctest Lines

  @mib 1_048_576

  setup do
    path = Path.join(test_dir(), "app.log")
    File.write!(path, "")
    %{path: path, kind: Lines.kind(scaled(4_000))}
  end

  defp on(ctx, line, from), do: %{"line" => line, "file" => ctx.path, "from" => from}
  defp append(ctx, text), do: File.write!(ctx.path, text, [:append])

  defp key(ctx, line, from) do
    {:ok, key} = ctx.kind.take.(on(ctx, line, from))
    key
  end

  defp read(ctx, key, mark), do: ctx.kind.read.(%{key => mark})[key]

  test "from the start an old line ends it; from now only a line that ends later", ctx do
    append(ctx, "ready 1\nrea")
    assert ctx.kind.take.(on(ctx, "^ready", "start")) == {:ended, "Its line: ready 1"}
    key = key(ctx, "^ready", "now")

    # The line under way at the ask has no newline yet. Once it has, it is matched whole.
    assert {:open, mark} = read(ctx, key, nil)
    append(ctx, "dy 2")
    assert {:open, ^mark} = read(ctx, key, mark)
    append(ctx, "\nready 3\n")
    assert read(ctx, key, mark) == {:ended, "Its line: ready 2"}
  end

  test "an ask out of shape, or for a file that cannot be read, is refused", ctx do
    take = ctx.kind.take
    good = on(ctx, "x", "now")
    assert take.(%{good | "line" => 1}) == {:refused, {:bad, "line"}}
    assert take.(%{good | "line" => "("}) == {:refused, {:bad_pattern, "("}}
    assert take.(%{good | "file" => "app.log"}) == {:refused, {:bad, "file"}}
    assert take.(%{good | "from" => 5}) == {:refused, {:bad, "from"}}
    none = ctx.path <> ".none"
    assert take.(%{good | "file" => none}) == {:refused, {:enoent, none}}
    dir = Path.dirname(ctx.path)
    assert take.(%{good | "file" => dir}) == {:refused, {:not_a_file, dir}}
  end

  test "a read takes 16 MiB, says what is left, and the next goes on from its mark", ctx do
    key = key(ctx, "^ready", "now")
    line = String.duplicate("x", 1_023) <> "\n"
    append(ctx, [String.duplicate(line, 17 * 1_024), "ready\n"])

    assert {:open, mark, said} = read(ctx, key, nil)
    assert said == "open, with #{@mib + 6} bytes of the file not read yet"
    assert mark =~ ~r/\A#{16 * @mib} false [0-9a-f]{32}\z/
    assert read(ctx, key, mark) == {:ended, "Its line: ready"}
  end

  test "of a line longer than 1 MiB only the first is matched, and the next line is whole", ctx do
    key = key(ctx, "ready", "now")
    append(ctx, [String.duplicate("x", 2 * @mib), "ready"])
    # Its head did not match, so the mark is inside it.
    assert {:open, mark} = read(ctx, key, nil)
    assert mark =~ " true "
    append(ctx, " still the long line\nnot yet\n")
    assert {:open, mark} = read(ctx, key, mark)
    assert mark =~ " false "
    append(ctx, ["ready ", String.duplicate("y", 2 * @mib), "\n"])
    assert {:ended, "Its line: ready yyy" <> _ = text} = read(ctx, key, mark)
    assert String.length(text) < 600
  end

  test "another file, a shorter one and one written anew read as gone, never as no match", ctx do
    append(ctx, "one\ntwo\n")
    key = key(ctx, "^ready", "now")
    assert {:open, mark} = read(ctx, key, nil)
    assert {:open, ^mark} = read(ctx, key, mark)

    # Shorter, then past the mark again with other bytes before it.
    File.write!(ctx.path, "one\n")
    assert read(ctx, key, mark) == :gone
    File.write!(ctx.path, "six\nten\nready\n")
    assert read(ctx, key, mark) == :gone

    File.write!(ctx.path <> ".new", "one\ntwo\nready\n")
    File.rename!(ctx.path <> ".new", ctx.path)
    assert read(ctx, key, mark) == :gone
    File.rm!(ctx.path)
    assert read(ctx, key, mark) == :gone
  end

  test "a pattern that takes too long has no answer, and the other waits have theirs", ctx do
    slow = key(ctx, "^(a|aa)+$", "now")
    quick = key(ctx, "b$", "now")
    append(ctx, [String.duplicate("a", 200), "b\n"])

    assert %{^slow => {:unknown, _}, ^quick => {:ended, "Its line: aaa" <> _}} =
             ctx.kind.read.(%{slow => nil, quick => nil})
  end
end
