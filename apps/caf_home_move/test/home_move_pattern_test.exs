defmodule CodingAgentFramework.HomeMovePatternTest do
  # The rewrite's look-up of old prefixes (F-977): a parent folder in the regex, and its name in
  # a map. It must answer as the one regex of every old prefix did, wherever that compiles.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.HomeMove.{Encoded, Files}

  import CodingAgentFramework.TestHost, only: [disk_dir: 0]

  # The one regex of every old prefix, the longest first, as `Files.compile/1` built it before.
  defp before(mapping) do
    escaped =
      for {old, new} <- mapping,
          do: {String.replace(old, "/", "\\/"), String.replace(new, "/", "\\/")}

    expanded = Enum.sort_by(Enum.uniq(mapping ++ escaped), &(-byte_size(elem(&1, 0))))
    olds = expanded |> Enum.map(&Regex.escape(elem(&1, 0))) |> Enum.join("|")
    regex = Regex.compile!("(?<![A-Za-z0-9._/-])(?:#{olds})(?![A-Za-z0-9._-])")
    {regex, Map.new(expanded)}
  end

  defp replaced_before(text, {regex, news}), do: Regex.replace(regex, text, &Map.fetch!(news, &1))
  defp counted_before(text, {regex, _}), do: length(Regex.scan(regex, text))

  # Names that are prefixes of each other, names a path's name may and may not hold, and bytes
  # around them.
  @names ["a", "ab", "a-b", "a.b", "b", "-x", "-x-y", "p 1", "é", ""]
  @bytes ["/", "\\/", " ", "-", ".", "_", "a", "x", "\"", "\n", <<0>>, "é", "1"]

  defp path do
    map(list_of(member_of(@names), min_length: 1, max_length: 4), &("/" <> Enum.join(&1, "/")))
  end

  defp mapping do
    gen all(olds <- uniq_list_of(path(), min_length: 1, max_length: 8)) do
      olds |> Enum.with_index() |> Enum.map(fn {old, i} -> {old, "/N#{i}"} end)
    end
  end

  defp text(mapping) do
    olds = Enum.map(mapping, &elem(&1, 0))
    json = Enum.map(olds, &String.replace(&1, "/", "\\/"))
    part = one_of([member_of(olds ++ json), member_of(@bytes), member_of(@names)])

    gen(all(parts <- list_of(part, max_length: 30)), do: Enum.join(parts))
  end

  property "F-977: replace and count answer as the one regex of every old prefix did" do
    check all(mapping <- mapping(), text <- text(mapping), max_runs: 2_000) do
      compiled = Files.compile(mapping)
      reference = before(mapping)
      assert Files.replace(text, compiled) == replaced_before(text, reference)
      assert Files.count(text, compiled) == counted_before(text, reference)
    end
  end

  property "F-977: a text holds an old prefix, as bytes or base64, as it holds one of the filter" do
    # `Encoded.fragments/1` needs three bytes of an old prefix, as every absolute path has.
    rooted = map(mapping(), fn mapping -> for {old, new} <- mapping, do: {"/r" <> old, new} end)

    check all(mapping <- rooted, text <- text(mapping), pad <- member_of(["", "x", "xy"])) do
      compiled = Files.compile(mapping)
      holds? = fn olds, text -> Enum.any?(olds, &String.contains?(text, &1)) end
      assert holds?.(compiled.filter, text) == holds?.(compiled.olds, text)

      encoded = Base.encode64(pad <> text)
      all = Encoded.fragments(compiled.olds).base64
      assert holds?.(Encoded.fragments(compiled.filter).base64, encoded) == holds?.(all, encoded)
    end
  end

  test "F-977: names that are prefixes of each other each map to their own" do
    mapping = [
      {"/r/p/-a-b-c", "/n/p/-n-b-c"},
      {"/r/p/-a-b", "/n/p/-n-b"},
      {"/r", "/n"}
    ]

    text = ~s(/r/p/-a-b-c/s /r/p/-a-b/s /r/p/-a-b-cd /r/p/-a /r/p/-a-b.)
    expected = ~s(/n/p/-n-b-c/s /n/p/-n-b/s /n/p/-a-b-cd /n/p/-a /n/p/-a-b.)

    assert Files.replace(text, mapping) == expected
    assert Files.replace(text, mapping) == replaced_before(text, before(mapping))
    assert Files.count(text, mapping) == 5
  end

  test "F-977: thousands of folder pairs compile, and each maps its own name" do
    pairs =
      for i <- 0..2_999,
          do: {"/h/claude/projects/-h-checkouts-p#{i}", "/h/acc/projects/-q#{i}"}

    compiled = Files.compile([{"/h/claude", "/h/acc"} | pairs])

    assert Files.replace("/h/claude/projects/-h-checkouts-p2999/s", compiled) ==
             "/h/acc/projects/-q2999/s"

    assert Files.replace(~s("\\/h\\/claude\\/projects\\/-h-checkouts-p7"), compiled) ==
             ~s("\\/h\\/acc\\/projects\\/-q7")

    # A name that is no pair: the account's own prefix maps at the same place, as it did.
    assert Files.replace("/h/claude/projects/-other", compiled) == "/h/acc/projects/-other"
  end

  test "F-977: an old prefix cut by the edge of a read is found in a binary file" do
    root = disk_dir()
    file = Path.join(root, "blob.bin")
    mapping = [{"/r/old/agents", "/r/new/agents"}]
    # The first read, of 1 MiB, ends inside the name `agents`.
    head = String.duplicate(<<0>>, 1_048_576 - byte_size("/r/old/ag"))

    File.write!(file, [head, "/r/old/agents/x", <<0>>])
    assert [{:binary, _, 1}] = Files.binaries([root], mapping)

    File.write!(file, [head, "/r/old/agentsX", <<0>>])
    assert Files.binaries([root], mapping) == []
  end
end
