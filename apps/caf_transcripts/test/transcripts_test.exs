defmodule CodingAgentFramework.TranscriptsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.{TestHost, Transcripts}
  alias CodingAgentFramework.Transcripts.{Fold, Table}

  doctest CodingAgentFramework.Transcripts
  doctest CodingAgentFramework.Transcripts.Fold
  doctest CodingAgentFramework.Transcripts.Table
  doctest CodingAgentFramework.Transcripts.Copy

  # Synthetic lines of each shape Claude Code 2.1.322 writes, and some it does not.
  defp line(map), do: JSON.encode!(map)

  defp prompt(id, text),
    do:
      line(%{
        type: "user",
        uuid: "u-#{id}",
        promptId: id,
        message: %{role: "user", content: text}
      })

  defp image_prompt(id),
    do:
      line(%{
        type: "user",
        promptId: id,
        message: %{
          content: [
            %{type: "image", source: %{type: "base64", data: "AA=="}},
            %{type: "text", text: "see"}
          ]
        }
      })

  defp assistant(msg, blocks, stop, tokens),
    do:
      line(%{
        type: "assistant",
        uuid: "a-#{msg}-#{length(blocks)}",
        message: %{
          id: msg,
          content: blocks,
          stop_reason: stop,
          usage: %{input_tokens: tokens, output_tokens: tokens}
        }
      })

  defp text(t), do: %{type: "text", text: t}

  defp agent_use(id),
    do: %{
      type: "tool_use",
      id: id,
      name: "Agent",
      input: %{subagent_type: "Explore", description: "look"}
    }

  defp agent_result(id, result),
    do:
      line(%{
        type: "user",
        message: %{content: [%{type: "tool_result", tool_use_id: id, content: "ok"}]},
        toolUseResult: result
      })

  defp notice(agent, tokens),
    do:
      line(%{
        type: "user",
        isMeta: true,
        message: %{
          content:
            "<task-notification>\n<task-id>#{agent}</task-id>\n<status>completed</status>\n" <>
              "<summary>done</summary>\n<usage><subagent_tokens>#{tokens}</subagent_tokens></usage>"
        }
      })

  # A subagent's own file and meta, of the shapes 2.1.322 writes (F-237's measurement, with
  # most fields cut): each line with `isSidechain: true` and the `agentId` its file name holds,
  # and the meta's `toolUseId` naming the parent's `Agent` call.
  defp agent_call(msg, id), do: assistant(msg, [agent_use(id)], "tool_use", 1)

  defp meta(tool_use, finished \\ false),
    do:
      line(
        Map.merge(
          %{
            agentType: "Explore",
            isBuiltIn: true,
            description: "look",
            toolUseId: tool_use,
            spawnDepth: 1,
            requestShape: "foreground"
          },
          if(finished, do: %{finished: true}, else: %{})
        )
      )

  defp side(agent, map),
    do: line(Map.merge(%{isSidechain: true, agentId: agent, sessionId: "s1"}, map))

  defp side_lines(agent, call) do
    side(agent, %{
      type: "user",
      parentUuid: nil,
      promptId: "p-side",
      timestamp: "2026-11-24T03:53:28.292Z",
      message: %{role: "user", content: "look around"}
    }) <>
      "\n" <>
      side(agent, %{
        type: "assistant",
        timestamp: "2026-11-24T03:53:29.000Z",
        message: %{
          id: "m-#{call}",
          content: [%{type: "tool_use", id: call, name: "Bash", input: %{}}],
          stop_reason: "tool_use"
        }
      }) <> "\n"
  end

  defp side_result(agent, call),
    do:
      side(agent, %{
        type: "user",
        timestamp: "2026-11-24T03:53:30.000Z",
        message: %{content: [%{type: "tool_result", tool_use_id: call, content: "ok"}]}
      })

  defp good_line do
    one_of([
      map(string(:alphanumeric, max_length: 12), &prompt("p-#{&1}", &1)),
      constant(image_prompt("p-img")),
      constant(line(%{type: "user", isMeta: true, message: %{content: "meta"}})),
      map(
        integer(0..50),
        &assistant(
          "m#{rem(&1, 3)}",
          [text("r#{&1}")],
          Enum.at(["end_turn", "tool_use", nil], rem(&1, 3)),
          &1
        )
      ),
      map(integer(0..3), &assistant("m-agent-#{&1}", [agent_use("t#{&1}")], "tool_use", 1)),
      map(
        integer(0..3),
        &agent_result("t#{&1}", %{status: "completed", agentId: "g#{&1}", totalTokens: 10})
      ),
      map(integer(0..3), &agent_result("t#{&1}", %{status: "async_launched", agentId: "g#{&1}"})),
      map(integer(0..3), &notice("g#{&1}", 5)),
      constant(
        line(%{
          type: "attachment",
          attachment: %{
            type: "queued_command",
            prompt: "<task-notification>\n<task-id>g1</task-id>\n<status>failed</status>"
          }
        })
      ),
      constant(line(%{type: "system", subtype: "turn_duration"})),
      constant(line(%{type: "summary", summary: "s", leafUuid: "x"})),
      constant(line(%{type: "last-prompt", lastPrompt: "x"})),
      constant(line(%{type: "user", isSidechain: true, message: %{content: "side"}}))
    ])
  end

  defp bad_line do
    one_of([
      constant(line(%{type: "brand-new-type"})),
      constant(line(%{no_type: 1})),
      constant("[1,2]"),
      constant(~s({"type":"user","message":)),
      constant(line(%{type: "assistant", message: "not a map"})),
      map(binary(max_length: 20), &("#" <> String.replace(&1, "\n", "")))
    ])
  end

  defp transcript(min \\ 0),
    do:
      map(
        list_of(one_of([good_line(), bad_line()]), min_length: min, max_length: 30),
        &Enum.map_join(&1, "", fn l -> l <> "\n" end)
      )

  defp fold_all(bytes) do
    {:ok, fold} = Fold.take(Fold.new(), bytes)
    fold
  end

  # Reads `file` as it grows to each cut, from where the fold stopped, through a stored copy.
  defp fold_in_pieces(file, cuts) do
    Enum.reduce(Enum.sort(cuts) ++ [byte_size(file)], Fold.new(), fn cut, fold ->
      from = Fold.read_from(fold)
      {:ok, fold} = Fold.take(fold, binary_part(file, from, max(cut - from, 0)))
      Table.load_fold(:erlang.term_to_binary(fold))
    end)
  end

  describe "the fold" do
    property "is total, counts each bad line, and resumes at any cut" do
      check all(
              lines <-
                list_of(one_of([good_line(), map(bad_line(), &{:bad, &1})]), max_length: 30),
              file =
                Enum.map_join(lines, "", fn
                  {:bad, l} -> l <> "\n"
                  l -> l <> "\n"
                end),
              cuts <- list_of(integer(0..max(byte_size(file), 1)), max_length: 6)
            ) do
        whole = fold_all(file)
        assert whole.offset == byte_size(file)
        assert whole.problem_count == Enum.count(lines, &match?({:bad, _}, &1))
        assert fold_in_pieces(file, Enum.map(cuts, &min(&1, byte_size(file)))) == whole
      end
    end

    property "a partial last line waits for the next read" do
      check all(file <- transcript(), extra <- good_line(), cut <- integer(0..byte_size(extra))) do
        partial = fold_all(file <> binary_part(extra, 0, cut))
        assert partial.offset == byte_size(file)

        assert fold_in_pieces(file <> extra <> "\n", [byte_size(file) + cut]) ==
                 fold_all(file <> extra <> "\n")
      end
    end

    property "a file that shrank or was replaced is found and read again" do
      check all(
              a <- transcript(1),
              b <- transcript(),
              cut <- integer(0..(byte_size(a) - 1))
            ) do
        fold = fold_all(a)
        shrunk = binary_part(a, 0, cut)
        from = Fold.read_from(fold)
        bytes = if from <= cut, do: binary_part(shrunk, from, cut - from), else: ""
        assert Fold.take(fold, bytes) == :rewritten

        replaced = "#{line(%{type: "system"})}\n" <> b

        seam_now =
          if byte_size(replaced) >= fold.offset,
            do: binary_part(replaced, from, fold.offset - from)

        case Fold.take(
               fold,
               if(seam_now, do: binary_part(replaced, from, byte_size(replaced) - from), else: "")
             ) do
          :rewritten -> assert seam_now != fold.seam
          {:ok, _} -> assert seam_now == fold.seam
        end
      end
    end
  end

  describe "what the fold answers" do
    test "the last reply, prompts, subagents and usage" do
      file =
        Enum.map_join(
          [
            prompt("p1", "go"),
            image_prompt("p2"),
            assistant("m1", [agent_use("t1")], "tool_use", 5),
            assistant("m1", [agent_use("t2"), agent_use("t3")], "tool_use", 7),
            agent_result("t1", %{status: "completed", agentId: "g1", totalTokens: 40}),
            agent_result("t2", %{status: "async_launched", agentId: "g2"}),
            notice("g2", 25),
            line(%{type: "unknown-kind"}),
            "{not json",
            assistant("m2", [text("first")], nil, 3),
            assistant("m2", [text("the end")], "end_turn", 4)
          ],
          "",
          &(&1 <> "\n")
        )

      fold = fold_all(file)
      assert %{text: "first\n\nthe end", message_id: "m2"} = fold.last_reply
      assert fold.ends_with_reply

      assert [
               %{prompt_id: "p1", text: "go", images: 0},
               %{prompt_id: "p2", text: "see", images: 1}
             ] = fold.prompts

      # m1 counts once at 7, m2 once at 4.
      assert fold.usage["input_tokens"] == 11
      assert %{state: :ended, tokens: 40, agent_id: "g1"} = fold.subagents["t1"]
      assert %{state: :ended, tokens: 25, status: "completed"} = fold.subagents["t2"]
      assert %{state: :open, tokens: nil} = fold.subagents["t3"]

      assert [%{reason: {:unknown_type, ~s("unknown-kind")}}, %{reason: :not_json}] =
               fold.problems

      later = fold_all(file <> prompt("p3", "more") <> "\n")
      refute later.ends_with_reply
      assert later.last_reply == fold.last_reply
    end

    test "a marked prompt after an offset" do
      before = prompt("p1", "[r-1] report") <> "\n"
      bytes = prompt("p2", "[r-2] second report") <> "\n"
      assert Fold.contains?(before <> bytes, "[r-1]", "report")
      refute Fold.contains?(bytes, "[r-1]", "report")
      refute Fold.contains?(bytes <> prompt("p3", "[r-3] cut"), "[r-3]", "cut")
    end

    # The shapes Claude Code 2.1.322 writes, names and paths replaced.
    test "a turn's time and its Stop hooks' summary" do
      turn = %{
        type: "system",
        subtype: "turn_duration",
        uuid: "s1",
        durationMs: 252_000,
        messageCount: 14,
        pendingBackgroundAgentCount: 0,
        isMeta: false
      }

      hooks = %{
        type: "system",
        subtype: "stop_hook_summary",
        uuid: "s2",
        hookCount: 2,
        hookInfos: [
          %{command: ~s(TOKEN=abc "$CLAUDE_PROJECT_DIR"/hooks/stop.sh --quiet), durationMs: 41},
          %{command: "bin/check"}
        ],
        hookErrors: ["Stop hook error: the check failed"],
        preventedContinuation: false,
        stopReason: "",
        hasOutput: true,
        level: "suggestion",
        toolUseID: "tu-9"
      }

      bare = %{type: "system", subtype: "stop_hook_summary", uuid: "s3", hookInfos: "odd"}
      bytes = Enum.map_join([turn, hooks, bare], &(line(&1) <> "\n"))

      assert %{entries: [t, h, b]} = Fold.entries(bytes, limit: 10)
      assert %{kind: "system", subtype: "turn_duration", text: "", duration_ms: 252_000} = t

      assert %{hook_count: 2, hook_errors: 1, prevented: false} = h
      assert h.hooks == [%{name: "stop.sh", duration_ms: 41}, %{name: "check", duration_ms: nil}]
      refute inspect(h) =~ "TOKEN"
      refute inspect(h) =~ "the check failed"

      assert %{hook_count: nil, hooks: [], hook_errors: 0, prevented: false} = b
    end

    test "a Stop hook's name never holds a part of a variable's value" do
      name = fn command ->
        line = %{type: "system", subtype: "stop_hook_summary", hookInfos: [%{command: command}]}
        %{entries: [%{hooks: [%{name: name}]}]} = Fold.entries(line(line) <> "\n", limit: 1)
        name
      end

      assert name.(~s(TOKEN="my secret" /opt/hooks/stop.sh)) == "stop.sh"
      assert name.(~s('/opt/my hooks/stop.sh' --quiet)) == "stop.sh"
      assert name.("TOKEN=$(echo secret | base64) stop.sh") == nil
      assert name.(~s(TOKEN="my secret stop.sh)) == nil
      assert name.("") == nil
    end
  end

  describe "the process, through a real Shell" do
    setup do
      dir = TestHost.test_dir()
      me = self()

      opts = [
        programs: TestHost.programs(),
        accounts: ["a"],
        db: Path.join(dir, "t.db"),
        notify: &send(me, {:cue, &1})
      ]

      %{dir: dir, path: Path.join(dir, "s1.jsonl"), opts: opts}
    end

    test "reads a file written in pieces, resumes after a restart, and reads a shrunk file again",
         ctx do
      {:ok, t} = Transcripts.start_link(ctx.opts)
      assert Transcripts.rows(t, "a") == :unread
      assert {:ok, %{ids: [id], failed: []}} = Transcripts.read(t, [{"a", "s1", ctx.path}])
      assert {:ok, %{problem: "no_file", offset: 0}} = Transcripts.session(t, "a", "s1")

      first = prompt("p1", "[r-1] go") <> "\n"
      reply = assistant("m1", [text("done")], "end_turn", 2) <> "\n"
      File.write!(ctx.path, first <> binary_part(reply, 0, 10))
      assert {:ok, %{ids: [^id]}} = Transcripts.read(t)
      assert_received {:cue, %{topic: "transcripts:test:a", ids: [^id]}}
      assert {:ok, %{offset: offset, last_reply: nil}} = Transcripts.session(t, "a", "s1")
      assert offset == byte_size(first)

      File.write!(ctx.path, binary_part(reply, 10, byte_size(reply) - 10), [:append])
      assert {:ok, %{ids: [^id]}} = Transcripts.read(t)

      assert {:ok, %{last_reply: %{text: "done"}, problem: nil}} =
               Transcripts.session(t, "a", "s1")

      assert {:ok, true} = Transcripts.contains(t, "a", "s1", "[r-1]", "go", 0)
      assert {:ok, false} = Transcripts.contains(t, "a", "s1", "[r-1]", "go", offset)

      # A restarted reader resumes at its offset: bytes before the seam are never read again.
      GenServer.stop(t)
      {:ok, t} = Transcripts.start_link(ctx.opts)
      junk = String.duplicate("x", byte_size(first) - 1) <> "\n"
      File.write!(ctx.path, junk <> reply <> prompt("p2", "next") <> "\n")
      assert {:ok, %{ids: [^id]}} = Transcripts.read(t)

      assert {:ok, %{problem_count: 0, prompts: [%{prompt_id: "p1"}, %{prompt_id: "p2"}]}} =
               Transcripts.session(t, "a", "s1")

      File.write!(ctx.path, first)
      assert {:ok, %{ids: [^id]}} = Transcripts.read(t)

      assert {:ok, %{problem: "rewritten", rewrites: 1, prompts: [_], last_reply: nil}} =
               Transcripts.session(t, "a", "s1")
    end

    test "a subagent's own file is found by listing, gives its agent id while it runs, and keeps its calls",
         ctx do
      dir = Path.join([ctx.dir, "s1", "subagents"])
      File.mkdir_p!(dir)
      # The parent's foreground `Agent` call, with no result yet: the fold knows no agent id.
      File.write!(ctx.path, prompt("p1", "go") <> "\n" <> agent_call("m1", "t1") <> "\n")
      File.write!(Path.join(dir, "agent-g1.meta.json"), meta("t1"))
      File.write!(Path.join(dir, "agent-g1.jsonl"), side_lines("g1", "c1"))
      {:ok, t} = Transcripts.start_link(ctx.opts)

      assert {:ok, %{failed: []}} = Transcripts.read(t, [{"a", "s1", ctx.path}])
      assert {:ok, row} = Transcripts.session(t, "a", "s1")
      assert %{agent_id: "g1", state: :open, description: "look"} = row.subagents["t1"]
      assert [%{id: "c1", name: "Bash", ended_at: nil}] = row.agent_tools["g1"]
      assert [%{name: "Agent"}] = row.tools
      assert %{"g1" => %{tool_use_id: "t1", problem: nil}} = row.files
      refute Map.has_key?(row.files["g1"], :seam)

      # The call ends; a second subagent's file appears after the first read, one bad line in it.
      File.write!(Path.join(dir, "agent-g1.jsonl"), side_result("g1", "c1") <> "\n", [:append])
      File.write!(ctx.path, agent_call("m2", "t2") <> "\n", [:append])
      File.write!(Path.join(dir, "agent-g2.meta.json"), meta("t2"))
      File.write!(Path.join(dir, "agent-g2.jsonl"), side_lines("g2", "c2") <> "{cut\n")
      assert {:ok, %{failed: []}} = Transcripts.read(t)
      assert {:ok, row} = Transcripts.session(t, "a", "s1")
      assert [%{id: "c1", ms: 1000}] = row.agent_tools["g1"]
      assert %{agent_id: "g2"} = row.subagents["t2"]
      assert [%{id: "c2"}] = row.agent_tools["g2"]
      assert [%{file: "agent-g2.jsonl", reason: :not_json}] = row.problems

      # A removed file is named gone; what was read of it stays, and the read goes on.
      File.rm!(Path.join(dir, "agent-g1.jsonl"))
      assert {:ok, %{failed: []}} = Transcripts.read(t)
      assert {:ok, row} = Transcripts.session(t, "a", "s1")
      assert %{"g1" => %{problem: "no_file"}, "g2" => %{problem: nil}} = row.files
      assert [%{id: "c1"}] = row.agent_tools["g1"]

      # One that comes back shorter is read again from its start.
      File.write!(Path.join(dir, "agent-g1.jsonl"), side_lines("g1", "c9"))
      assert {:ok, %{failed: []}} = Transcripts.read(t)
      assert {:ok, row} = Transcripts.session(t, "a", "s1")
      assert %{"g1" => %{problem: "rewritten"}} = row.files
      assert [%{id: "c9"}] = row.agent_tools["g1"]
    end

    test "a subagent that finished before the first read is not read; a running one's first read is bounded",
         ctx do
      dir = Path.join([ctx.dir, "s1", "subagents"])
      File.mkdir_p!(dir)
      File.write!(ctx.path, agent_call("m1", "t1") <> "\n" <> agent_call("m2", "t2") <> "\n")
      File.write!(Path.join(dir, "agent-g1.meta.json"), meta("t1", true))
      File.write!(Path.join(dir, "agent-g1.jsonl"), side_lines("g1", "c1"))

      # A running one with three calls, more than the bound: only the last part is read.
      long = Enum.map_join(1..3, &side_lines("g2", "k#{&1}"))
      File.write!(Path.join(dir, "agent-g2.meta.json"), meta("t2"))
      File.write!(Path.join(dir, "agent-g2.jsonl"), long)
      bound = byte_size(side_lines("g2", "k3")) + 10
      {:ok, t} = Transcripts.start_link(Keyword.put(ctx.opts, :first_read, bound))

      assert {:ok, %{failed: []}} = Transcripts.read(t, [{"a", "s1", ctx.path}])
      assert {:ok, row} = Transcripts.session(t, "a", "s1")
      assert %{agent_id: "g1"} = row.subagents["t1"]
      assert %{"g1" => %{not_read: :finished, finished: true, offset: 0}} = row.files
      refute Map.has_key?(row.agent_tools, "g1")

      assert %{agent_id: "g2"} = row.subagents["t2"]
      assert %{"g2" => %{partial: true, not_read: nil}} = row.files
      assert row.files["g2"].offset == byte_size(long)
      assert [%{id: "k3"}] = row.agent_tools["g2"]
      assert row.problems == []

      # The running one goes on from its offset; the finished one, grown, is still not read.
      File.write!(Path.join(dir, "agent-g2.jsonl"), side_result("g2", "k3") <> "\n", [:append])
      File.write!(Path.join(dir, "agent-g1.jsonl"), side_result("g1", "c1") <> "\n", [:append])
      assert {:ok, %{failed: []}} = Transcripts.read(t)
      assert {:ok, row} = Transcripts.session(t, "a", "s1")
      assert [%{id: "k3", ms: 1000}] = row.agent_tools["g2"]
      assert %{"g1" => %{not_read: :finished}} = row.files
      refute Map.has_key?(row.agent_tools, "g1")
    end

    test "a subagent ends when its meta says finished, before its notice, which moves nothing (F-594)",
         ctx do
      dir = Path.join([ctx.dir, "s1", "subagents"])
      File.mkdir_p!(dir)
      launch = agent_result("t1", %{status: "async_launched", agentId: "g1"})
      File.write!(ctx.path, agent_call("m1", "t1") <> "\n" <> launch <> "\n")
      File.write!(Path.join(dir, "agent-g1.meta.json"), meta("t1"))
      File.write!(Path.join(dir, "agent-g1.jsonl"), side_lines("g1", "c1"))
      {:ok, t} = Transcripts.start_link(ctx.opts)

      assert {:ok, %{failed: []}} = Transcripts.read(t, [{"a", "s1", ctx.path}])
      assert {:ok, row} = Transcripts.session(t, "a", "s1")
      assert %{state: :background, ended_at: nil} = row.subagents["t1"]

      # Its last entry, then the flag: Claude Code writes the meta again with `finished: true`.
      File.write!(Path.join(dir, "agent-g1.jsonl"), side_result("g1", "c1") <> "\n", [:append])
      File.write!(Path.join(dir, "agent-g1.meta.json"), meta("t1", true))
      assert {:ok, %{failed: []}} = Transcripts.read(t)
      assert {:ok, row} = Transcripts.session(t, "a", "s1")
      ended = %{state: :ended, ended_at: "2026-11-24T03:53:30.000Z", status: nil, tokens: nil}
      assert Map.take(row.subagents["t1"], Map.keys(ended)) == ended
      assert %{"g1" => %{finished: true}} = row.files

      # The notice reaches the parent's file later: it fills the end's status and tokens only.
      File.write!(ctx.path, notice("g1", 812) <> "\n", [:append])
      assert {:ok, %{failed: []}} = Transcripts.read(t)
      assert {:ok, row} = Transcripts.session(t, "a", "s1")
      notified = %{ended | status: "completed", tokens: 812}
      assert Map.take(row.subagents["t1"], Map.keys(notified)) == notified
    end

    test "a long main file's first read takes its last part; a short one is read whole (F-244)",
         ctx do
      dir = Path.join([ctx.dir, "s1", "subagents"])
      File.mkdir_p!(dir)
      # The `Agent` call that started g1 is far before the bound; the last call is inside it.
      start = prompt("p1", "go") <> "\n" <> agent_call("m1", "t1") <> "\n"
      filler = Enum.map_join(1..50, &(prompt("p-#{&1}", "more") <> "\n"))
      last = assistant("m9", [%{type: "tool_use", id: "b9", name: "Bash"}], "tool_use", 1) <> "\n"
      long = start <> filler <> last
      File.write!(ctx.path, long)
      File.write!(Path.join(dir, "agent-g1.meta.json"), meta("t1"))
      File.write!(Path.join(dir, "agent-g1.jsonl"), side_lines("g1", "c1"))
      short = Path.join(ctx.dir, "s2.jsonl")
      File.write!(short, start)
      bound = byte_size(last) + 200
      {:ok, t} = Transcripts.start_link(Keyword.put(ctx.opts, :first_read, bound))

      assert {:ok, %{failed: []}} =
               Transcripts.read(t, [{"a", "s1", ctx.path}, {"a", "s2", short}])

      assert {:ok, row} = Transcripts.session(t, "a", "s1")
      assert %{partial: true, offset: offset, problems: []} = row
      assert offset == byte_size(long)
      assert [%{id: "b9", name: "Bash", ended_at: nil}] = row.tools
      refute Enum.any?(row.prompts, &(&1.prompt_id == "p1"))

      # g1's call is before the cut: its row stays, from its meta, with what the meta alone says.
      assert %{"t1" => %{agent_id: "g1", state: :open, type: "Explore", description: "look"}} =
               row.subagents

      assert [%{id: "c1"}] = row.agent_tools["g1"]

      assert {:ok, %{partial: false, prompts: [%{prompt_id: "p1"}]} = whole} =
               Transcripts.session(t, "a", "s2")

      assert %{"t1" => %{description: "look"}} = whole.subagents

      # The partial fold goes on from its offset, as a stored fold does.
      done =
        line(%{type: "user", message: %{content: [%{type: "tool_result", tool_use_id: "b9"}]}})

      File.write!(ctx.path, done <> "\n", [:append])
      assert {:ok, %{failed: []}} = Transcripts.read(t)

      assert {:ok, %{partial: true, tools: [%{id: "b9"}], offset: offset}} =
               Transcripts.session(t, "a", "s1")

      assert offset == byte_size(long) + byte_size(done) + 1
    end

    test "a text read from an offset takes at most the bound, and a read with none runs to the end",
         ctx do
      whole = Enum.map_join(1..3_000, &(prompt("p#{&1}", "go") <> "\n"))
      File.write!(ctx.path, whole)
      size = byte_size(whole)
      {:ok, t} = Transcripts.start_link(ctx.opts)
      {:ok, _} = Transcripts.read(t, [{"a", "s1", ctx.path}])
      assert {:ok, %{offset: ^size}} = Transcripts.session(t, "a", "s1")

      assert {:ok, %{bytes: bytes, from: 5}} = Transcripts.text(t, "a", "s1", 5, max: 100)
      assert bytes == binary_part(whole, 5, 100)

      assert {:ok, %{bytes: bytes, from: from}} =
               Transcripts.text(t, "a", "s1", size - 50, max: 500)

      assert {bytes, from} == {binary_part(whole, size - 50, 50), size - 50}

      assert {:ok, %{bytes: bytes, from: from}} =
               Transcripts.text(t, "a", "s1", {:last, 300}, max: 20)

      assert {bytes, from} == {binary_part(whole, size - 300, 20), size - 300}

      assert {:ok, %{bytes: bytes}} = Transcripts.text(t, "a", "s1", 10)
      assert byte_size(bytes) == size - 10
    end

    test "a failed shell leaves the session as it was", ctx do
      File.write!(ctx.path, prompt("p1", "go") <> "\n")
      {:ok, t} = Transcripts.start_link(ctx.opts)
      {:ok, _} = Transcripts.read(t, [{"a", "s1", ctx.path}])
      GenServer.stop(t)

      programs = TestHost.programs(TestHost.host(), %{tail: "/nonexistent/tail"})
      {:ok, t} = Transcripts.start_link(Keyword.put(ctx.opts, :programs, programs))
      File.write!(ctx.path, prompt("p2", "more") <> "\n", [:append])
      assert {:ok, %{ids: [], failed: [{"a", "s1", {:sh, 127, _}}]}} = Transcripts.read(t)
      assert {:ok, %{prompts: [_]}} = Transcripts.session(t, "a", "s1")
      assert {:refused, :unknown_session} = Transcripts.contains(t, "a", "nope", "m", "t", 0)
    end

    # F-405 (F-401's new-1): the offset was served by the reader's process, so it waited
    # behind the reads queued before it. Here a tail stand-in holds each read until the test
    # lets it go; the offset answers meanwhile, and two readers in one VM keep their own.
    test "an offset answers while the reader is held in a read, and each reader keeps its own",
         ctx do
      gate = Path.join(ctx.dir, "gate")
      held = Path.join(ctx.dir, "held")
      tail = Path.join(ctx.dir, "held-tail")
      sh = TestHost.program!(:sh)

      File.write!(tail, """
      #!#{sh}
      if [ -e "#{gate}" ]; then
        : > "#{held}"
        while [ -e "#{gate}" ]; do sleep 0.05; done
      fi
      exec #{TestHost.program!(:tail)} "$@"
      """)

      File.chmod!(tail, 0o755)
      programs = TestHost.programs(TestHost.host(), %{tail: tail})
      one = prompt("p1", "go") <> "\n"
      File.write!(ctx.path, one)
      {:ok, t} = Transcripts.start_link(Keyword.put(ctx.opts, :programs, programs))
      {:ok, %{failed: []}} = Transcripts.read(t, [{"a", "s1", ctx.path}])

      other = Path.join(ctx.dir, "other")
      File.mkdir_p!(other)
      two = Path.join(other, "s1.jsonl")
      File.write!(two, one <> one)
      opts = Keyword.put(ctx.opts, :db, Path.join(other, "t.db"))
      {:ok, u} = Transcripts.start_link(opts)
      {:ok, %{failed: []}} = Transcripts.read(u, [{"a", "s1", two}])

      # The reader is held in a text read: the offset still answers, and so does the other
      # reader's, each its own.
      File.write!(gate, "")
      File.write!(ctx.path, one, [:append])

      reading =
        Task.async(fn -> Transcripts.text(t, "a", "s1", 0, timeout: TestHost.scaled(60_000)) end)

      {:ok, _} =
        TestHost.await(fn -> if File.exists?(held), do: {:ok, true} end, TestHost.scaled(30_000))

      assert {:ok, byte_size(one)} == Transcripts.offset(t, "a", "s1")
      assert {:ok, 2 * byte_size(one)} == Transcripts.offset(u, "a", "s1")
      assert {:refused, :unknown_session} = Transcripts.offset(t, "a", "s2")
      assert Task.yield(reading, 0) == nil

      File.rm!(gate)
      assert {:ok, %{bytes: bytes, from: 0}} = Task.await(reading, TestHost.scaled(60_000))
      assert bytes == one <> one

      # A read moves it before it answers; a reader that ended leaves no offset behind.
      {:ok, %{failed: []}} = Transcripts.read(t)
      assert {:ok, 2 * byte_size(one)} == Transcripts.offset(t, "a", "s1")

      # A file shrunk is folded again from its start, and its count of rewrites moves.
      File.write!(ctx.path, one)
      {:ok, %{failed: []}} = Transcripts.read(t)
      reached = {:ok, %{offset: byte_size(one), rewrites: 1}}
      assert reached == Transcripts.reached(t, "a", "s1")
      GenServer.stop(t)
      assert {:refused, :no_transcripts} = Transcripts.offset(t, "a", "s1")

      # Started again, with no pass and no read, it answers what it stored: the offset and the
      # rewrites, which a kept read stands on (F-834, `TurnKept.tla`'s ReaderRestart).
      {:ok, t} = Transcripts.start_link(Keyword.put(ctx.opts, :programs, programs))
      assert reached == Transcripts.reached(t, "a", "s1")
    end

    # F-767: a settle pass read each row's transcript through the reader's process, and waited
    # behind its reads, 5 s a row. A file's text read in its caller answers while the reader
    # handles no message, a session it never read included.
    test "a file's text is read in its caller while the reader is held", ctx do
      one = prompt("p1", "go") <> "\n"
      File.write!(ctx.path, one <> one)
      {:ok, t} = Transcripts.start_link(ctx.opts)
      :ok = :sys.suspend(t)

      assert {:ok, %{bytes: ^one, from: from}} =
               Transcripts.file_text(t, ctx.path, byte_size(one),
                 timeout: TestHost.scaled(30_000)
               )

      assert from == byte_size(one)
      assert {:ok, %{bytes: ""}} = Transcripts.file_text(t, ctx.path, 2 * byte_size(one))
      gone = Path.join(ctx.dir, "none.jsonl")
      assert {:refused, :no_file} = Transcripts.file_text(t, gone, 0)
      assert {:unknown, {:timeout, 0}} = Transcripts.file_text(t, ctx.path, 0, timeout: 0)
      assert {:refused, {:bad, :timeout}} = Transcripts.file_text(t, ctx.path, 0, timeout: -1)

      :ok = :sys.resume(t)
      GenServer.stop(t)
      assert {:refused, :no_transcripts} = Transcripts.file_text(t, ctx.path, 0)
    end

    test "one Transcripts over every account: a session id in two accounts is two rows, read on its interval",
         ctx do
      moved = Path.join(ctx.dir, "s1-b.jsonl")
      File.write!(ctx.path, prompt("p1", "go") <> "\n")
      File.write!(moved, prompt("p1", "go") <> "\n" <> prompt("p2", "on") <> "\n")
      {:ok, t} = Transcripts.start_link(Keyword.put(ctx.opts, :accounts, ["a", "b", "c"]))

      sessions = [{"a", "s1", ctx.path}, {"b", "s1", moved}]
      assert {:ok, %{ids: [one, two], failed: []}} = Transcripts.read(t, sessions)
      assert_received {:cue, %{topic: "transcripts:test:a", ids: [^one]}}
      assert_received {:cue, %{topic: "transcripts:test:b", ids: [^two]}}
      assert Transcripts.rows(t, "c") == :unread
      assert {:ok, %{prompts: [_]}} = Transcripts.session(t, "a", "s1")
      assert {:ok, %{prompts: [_, _]}} = Transcripts.session(t, "b", "s1")

      # Every known session, and a read row for every account, on the reader's own interval.
      GenServer.stop(t)
      opts = ctx.opts |> Keyword.put(:accounts, ["a", "b", "c"]) |> Keyword.put(:interval, 60_000)
      {:ok, _} = Transcripts.start_link(opts)
      assert_receive {:cue, %{topic: "transcripts:test:c", ids: []}}
    end

    # F-877: `Delegates` asks at its start, when this reader may be in its first long pass.
    test "its interval is answered while the reader is held, and none as none", ctx do
      {:ok, none} = Transcripts.start_link(Keyword.delete(ctx.opts, :interval))
      assert Transcripts.interval(none) == {:ok, nil}
      GenServer.stop(none)

      {:ok, held} = Transcripts.start_link(Keyword.put(ctx.opts, :interval, 60_000))
      :ok = :sys.suspend(held)
      assert Transcripts.interval(held) == {:ok, 60_000}
      :ok = :sys.resume(held)
      GenServer.stop(held)
      assert Transcripts.interval(held) == {:refused, :no_transcripts}
    end
  end

  # F-325: an idle read wrote its reads row, so it took the file's write lock every interval.
  test "a read that changes nothing writes nothing after the first; new bytes still write" do
    dir = TestHost.test_dir()
    path = Path.join(dir, "s1.jsonl")
    me = self()
    db_path = Path.join(dir, "t.db")
    opts = [programs: TestHost.programs(), accounts: ["a"], db: db_path, notify: &send(me, &1)]
    opts = opts ++ [read_mark: &send(me, {:mark, &1})]
    {:ok, t} = Transcripts.start_link(opts)
    File.write!(path, prompt("p1", "go") <> "\n")
    assert {:ok, %{ids: [id], failed: []}} = Transcripts.read(t, [{"a", "s1", path}])
    {:ok, db} = Table.open(db_path)
    {:ok, %{read_at: at, rows: [row]}} = Transcripts.rows(t, "a")

    version = version(db)
    for _ <- 1..20, do: assert({:ok, %{ids: [], failed: []}} = Transcripts.read(t))
    assert version(db) == version
    assert {:ok, %{read_at: ^at, rows: [^row]}} = Transcripts.rows(t, "a")
    # Each read, the idle ones too, tells its time (F-712).
    for _ <- 1..21,
        do: assert_received({:mark, %{topic: "transcripts:test:a", read_at: m}} when m >= at)

    File.write!(path, assistant("m1", [text("done")], "end_turn", 2) <> "\n", [:append])
    assert {:ok, %{ids: [^id]}} = Transcripts.read(t)
    assert version(db) != version
    assert_receive %{topic: "transcripts:test:a", ids: [^id]}
    assert {:ok, %{rows: [new]}} = Table.rows(db, row.host, "a")
    assert new != row
  end

  # F-870: a part that a cue wakes skips a session whose place did not move, so the place moves
  # before the cue. The notify function runs in the reader, between the two.
  test "a cue comes after its sessions' places moved, and every place is read at once" do
    dir = TestHost.test_dir()
    me = self()

    notify = fn %{topic: topic} ->
      send(me, {:cued, topic, Transcripts.all_reached(self())})
    end

    db = Path.join(dir, "t.db")
    opts = [programs: TestHost.programs(), accounts: ["a", "b"], db: db, notify: notify]
    {:ok, t} = Transcripts.start_link(opts)
    assert Transcripts.all_reached(t) == {:ok, %{}}
    line = prompt("p1", "go") <> "\n"

    sessions =
      for {account, sid} <- [{"a", "s1"}, {"a", "s2"}, {"b", "s1"}] do
        path = Path.join(dir, "#{account}-#{sid}.jsonl")
        File.write!(path, line)
        {account, sid, path}
      end

    assert {:ok, %{failed: []}} = Transcripts.read(t, sessions)
    place = %{offset: byte_size(line), rewrites: 0}
    all = {:ok, for({a, sid, _} <- sessions, into: %{}, do: {{a, sid}, place})}
    assert_receive {:cued, "transcripts:test:a", ^all}
    assert_receive {:cued, "transcripts:test:b", ^all}
    assert Transcripts.all_reached(t) == all

    # One session's row is the account's row of it, found by the table's key.
    {:ok, %{rows: rows}} = Transcripts.rows(t, "a")
    for row <- rows, do: assert(Transcripts.session(t, "a", row.session_id) == {:ok, row})
    assert {:refused, :unknown_session} = Transcripts.session(t, "b", "s2")

    GenServer.stop(t)
    assert Transcripts.all_reached(t) == {:refused, :no_transcripts}
  end

  defp version(db), do: CodingAgentFramework.Store.query(db, "PRAGMA data_version", [])
end
