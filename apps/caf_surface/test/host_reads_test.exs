defmodule CodingAgentFramework.HostReadsTest do
  # The two sides of a read without a link between them: the test plays the link. `node_test.exs` has
  # them over a real one.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  doctest CodingAgentFramework.HostReads

  alias CodingAgentFramework.{HostReads, Link, Transcripts}

  # Less than the 5 s that a question may wait.
  @subject_at_once 4_000
  @run %{host: "mac", agent: "d1", fence: 2}

  # The link's parts of a host, whose link is this test. `now` is what the link says of itself.
  defp part(now, heard \\ []) do
    test = self()
    {:ok, reads} = Link.Reads.start_link(link: test, asks: HostReads.asks())

    {:ok, heard} =
      Link.Heard.start_link([host: "mac", timer: fn m, _ -> send(test, m) end] ++ heard)

    send(reads, {:link_now, test, now})
    fn part -> {:ok, %{reads: reads, heard: heard}[part]} end
  end

  defp up(kinds \\ ["transcript", "file"]), do: {:up, 1, kinds}

  test "a host that is off is refused at once, with since when, and one just cut is not off" do
    off = part(:down, clock: fn -> 5_000 end)
    began = System.monotonic_time(:millisecond)
    assert HostReads.page(off, @run, []) == {:refused, {:host_cut, "mac"}}

    # The time without a word is over.
    {:ok, heard} = off.(:heard)
    assert_receive {:unheard, _} = over
    send(heard, over)
    assert HostReads.page(off, @run, []) == {:refused, {:host_off, "mac", 5_000}}
    assert HostReads.file(off, @run, "a.txt", []) == {:refused, {:host_off, "mac", 5_000}}

    :ok = Link.Heard.event(heard, :removed)
    assert HostReads.page(off, @run, []) == {:refused, {:host_removed, "mac"}}
    assert System.monotonic_time(:millisecond) - began < @subject_at_once
  end

  test "a host whose link ended, or that the config does not have, is refused by its name" do
    for {why, reason} <- [
          {{:ended, :killed, 7}, {:host_off, "mac", 7}},
          {:unknown_host, {:host_off, "mac", nil}},
          {:starting, {:host_cut, "mac"}}
        ] do
      answer = HostReads.page(fn _ -> {:refused, why} end, @run, [])
      assert answer == {:refused, reason}
      assert HostReads.text(answer, 60_007) =~ "The host mac" or reason == {:host_cut, "mac"}
    end
  end

  test "a host of an older release is not asked" do
    assert HostReads.file(part(up(["other"])), @run, "a", []) ==
             {:refused, {:other_release, "mac"}}
  end

  # What the instance answers for each word of a node, as the node writes it.
  test "a node's refusals come back as they were made there" do
    page = fn why -> HostReads.answers(fn "d1" -> row() end, fn _, _ -> why end)["transcript"] end
    of = %{"agent" => "d1", "fence" => 2, "limit" => 5, "max_bytes" => 9}

    for {why, back} <- [
          {{:refused, :no_file}, {:refused, :no_file}},
          {{:refused, {:bad, :from}}, {:refused, {:bad, :from}}},
          # These may hold a path of that host.
          {{:refused, :other}, {:unknown, {:read_failed, "mac"}}},
          {{:unknown, {:host, {:exit, 2, "/home/x"}}}, {:unknown, {:read_failed, "mac"}}}
        ] do
      assert asked(page.(why).(of)) == back
    end

    # The fence is looked at first, so the reader is not asked for another run's page.
    never = fn _, _ -> flunk("the reader was asked") end
    answers = HostReads.answers(fn "d1" -> row() end, never)
    old = fn n -> answers["transcript"].(%{of | "fence" => n}) end
    for n <- [1, 3], do: assert(asked(old.(n)) == {:refused, {:old_run, "mac"}})
    # An agent that this host started by itself has no fence.
    own = HostReads.answers(fn "d1" -> %{start_order: nil, cwd: "/"} end, never)
    assert asked(own["file"].(Map.put(of, "path", "a"))) == {:refused, {:old_run, "mac"}}
  end

  defp row, do: %{start_order: "3:17:2", cwd: "/no/such/tree"}

  test "a page of another release is refused, and one too large, and a cut is not known" do
    # A whole page, but one of its words is none that this release has.
    keys = ~w(entries next older reset queue file compaction)a
    whole = :erlang.term_to_binary(Map.new(keys, &{&1, :a_word_of_every_release}))
    assert {:ok, %{entries: _}, _} = asked({:ok, %{page: Base.encode64(whole)}})
    term = :binary.replace(whole, "a_word_of_every", "no_word_of_this", [:global])

    for page <- [term, :erlang.term_to_binary(%{entries: []})] do
      answer = {:ok, %{page: Base.encode64(page)}}
      assert asked(answer) == {:refused, {:other_release, "mac"}}
    end

    assert asked({:refused, %{read: "too_large", size: 9, bound: 8}}) == {:refused, :too_large}
    assert asked(:cut) == {:unknown, {:host_cut, "mac"}}
  end

  test "a host that does not answer in time is named" do
    # In the place of `Link.Reads`, which says so once the question's time is over.
    reads = spawn_link(fn -> each_late() end)
    part = fn :reads -> {:ok, reads} end
    assert HostReads.page(part, @run, []) == {:unknown, {:late, "mac"}}
    assert HostReads.file(part, @run, "a", []) == {:unknown, {:late, "mac"}}
  end

  defp each_late do
    receive do
      {:"$gen_call", from, {:ask, _kind, _of, within}} ->
        GenServer.reply(from, {:unknown, {:timeout, within}})
    end

    each_late()
  end

  test "each reason in the module's table has words for a person" do
    {:docs_v1, _, _, _, %{"en" => doc}, _, _} = Code.fetch_docs(HostReads)
    [_, table] = String.split(doc, "| Reason | What it means |")
    [table, _] = String.split(table, "\n\n", parts: 2)

    reasons =
      for [reason] <-
            Regex.scan(~r/`(\{:(?:refused|unknown), .+?\})`[,| ]/, table, capture: :all_but_first),
          do: reason

    # No row is passed over, and one row has two.
    assert length(reasons) == length(Regex.scan(~r/^\| `/m, table)) + 1

    for reason <- reasons do
      {answer, _} = Code.eval_string(reason, host: "mac", since: 0)
      assert {reason, text} = {reason, HostReads.text(answer, 60_000)}
      assert is_binary(text), "no words for #{reason}"
      if reason =~ "host}" or reason =~ "host,", do: assert(text =~ "mac")
    end
  end

  describe "a page of the default size fits" do
    setup do
      dir = test_dir()
      opts = [programs: programs(), accounts: ["a"], db: Path.join(dir, "t.db")]
      {:ok, t} = Transcripts.start_link(opts)
      path = Path.join(dir, "s1.jsonl")

      # A node adds the compaction.
      page = fn _row, opts ->
        with {:ok, page} <- Transcripts.conversation(t, path, opts),
             do: {:ok, Map.put(page, :compaction, nil)}
      end

      %{dir: dir, path: path, node: HostReads.answers(fn "d1" -> row() end, page)["transcript"]}
    end

    # Its text is in the entry twice, so it is the largest that a file's part was measured to give.
    test "with one long prompt", %{path: path, node: node} do
      # The one before it is not read: both together are too large.
      long = line("user", String.duplicate("prompt ", 9_200))
      File.write!(path, long <> long)
      assert {:ok, %{entries: [%{kind: "prompt"}]}, _} = asked(node, [])
    end

    test "with the long results of ten subagents", %{dir: dir, path: path, node: node} do
      File.write!(path, line("user", "go"))
      side = Path.join([dir, "s1", "subagents"])
      File.mkdir_p!(side)

      for n <- 1..10 do
        text = String.duplicate("result ", 3_000)
        File.write!(Path.join(side, "agent-a#{n}.jsonl"), Enum.map_join(1..5, &call(&1, text)))
      end

      assert {:ok, %{entries: entries}, read} = asked(node, subagents: true)
      assert {length(entries), read[:limit]} == {8, 8}
    end
  end

  defp line(type, content),
    do: JSON.encode!(%{type: type, uuid: "u", message: %{content: content}}) <> "\n"

  defp call(n, text) do
    use = %{type: "tool_use", id: "c#{n}", name: "Bash", input: %{command: "ls"}}
    result = %{type: "tool_result", tool_use_id: "c#{n}", content: text}
    line("assistant", [use]) <> line("user", [result])
  end

  # Asks for a page, and brings `answer` as the link does, or cuts the link. A function answers the
  # question itself, as a node does.
  defp asked(answer, opts \\ [limit: 500, max_bytes: 1_000_000]) do
    part = part(up())
    {:ok, reads} = part.(:reads)
    ask = Task.async(fn -> HostReads.page(part, @run, opts) end)
    assert_receive {:read_out, 1, line}, scaled(5_000)
    {:ok, {:q, ref, "transcript", of, _left}} = Link.Wire.decode(line)
    assert %{"agent" => "d1", "fence" => 2} = of
    # More than a page may have is not asked for.
    if opts[:limit] == 500, do: assert(%{"limit" => 100, "max_bytes" => 131_072} = of)

    if answer == :cut do
      send(reads, {:link_now, self(), :down})
    else
      answer = if is_function(answer), do: answer.(of), else: answer
      line = Link.Wire.encode({:a, ref, answer})
      # `Link.Reads` of the node would refuse it.
      assert byte_size(line) <= Link.Reads.longest()
      {:ok, line} = Link.Wire.decode(line)
      send(reads, {:link_line, 1, line})
    end

    Task.await(ask, scaled(10_000))
  end
end
