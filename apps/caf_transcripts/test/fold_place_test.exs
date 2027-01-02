defmodule CodingAgentFramework.Transcripts.FoldPlaceTest do
  # F-834 (`model/tla/TurnPlace.tla`): a place folded chunk by chunk, stored and read back
  # between chunks, answers what `Fold.turns/2` and `Fold.reply_to/2` answer over the whole text.
  # Its lines come from a few calls and small pools of ids, so commands, subagents, stops,
  # notifications and marks meet each other, within a chain and across a chunk's end.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CodingAgentFramework.Transcripts.Fold

  @mark "[delivery b-1]"

  defp marks(text),
    do: List.flatten(Regex.scan(~r/\[delivery ([^\]]+)\]/, text, capture: :all_but_first))

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp user(content), do: line(%{type: "user", message: %{role: "user", content: content}})

  defp notice(task, tool_use, extra \\ ""),
    do:
      "<task-notification><task-id>#{task}</task-id><tool-use-id>#{tool_use}</tool-use-id>" <>
        "<status>completed</status></task-notification>#{extra}"

  defp assistant(id, uuid, stop, content),
    do:
      line(%{
        type: "assistant",
        uuid: uuid,
        message: %{id: id, stop_reason: stop, content: content}
      })

  defp text(t), do: %{type: "text", text: t}
  defp call(id, name, input), do: %{type: "tool_use", id: id, name: name, input: input}

  defp result(tu, extra),
    do:
      line(%{
        type: "user",
        message: %{
          role: "user",
          content: [%{type: "tool_result", tool_use_id: tu, content: "ok"}]
        },
        toolUseResult: extra
      })

  defp brief, do: user("Review it. #{@mark}")

  # A compaction's two lines (F-449), its summary quoting the brief, a message and a notice.
  defp boundary do
    line(%{
      type: "system",
      subtype: "compact_boundary",
      compactMetadata: %{trigger: "auto", preTokens: 9}
    })
  end

  defp summary do
    quoted = "Review it. #{@mark} And this? [delivery m-9] " <> notice("T1", "tu1")

    line(%{
      type: "user",
      isCompactSummary: true,
      message: %{role: "user", content: "Summary:\n1. Asked:\n  #{quoted}"}
    })
  end

  # What each call id of a run is, for the whole run: a tool, and the task it starts or stops.
  #
  # F-1106: Claude Code gives each call an id of its own and each task one call. A task's notice
  # names both, or the `SendMessage` call that resumed the subagent, or no call. Ids drawn apart
  # from each other made a notice of one subagent's call and another's task: the whole text then
  # gives it to the first, which had ended, and the place, which keeps only open work, to the
  # second. None of 1,059 notices in real transcripts was such a one, so no run draws one. A line
  # may still come twice, or before its call, which is more than Claude Code writes.
  defp calls_gen do
    bind(list_of(member_of([:bg, :fg, :agent, :named]), length: 2), fn kinds ->
      calls = for {kind, n} <- Enum.with_index(kinds, 1), do: {"tu#{n}", kind, task(kind, n)}
      names = if :named in kinds, do: ["w1"], else: []
      targets = names ++ for {_, _, task} <- calls, do: task
      map(member_of(targets), &[{"tu3", :stop, &1} | calls])
    end)
  end

  defp task(kind, n) when kind in [:bg, :fg], do: "T#{n}"
  defp task(_agent, n), do: "a#{n}"

  defp call_of({id, :bg, _}),
    do: call(id, "Bash", %{command: "sleep 9", run_in_background: true})

  defp call_of({id, :fg, _}), do: call(id, "Bash", %{command: "make"})
  defp call_of({id, :agent, _}), do: call(id, "Agent", %{description: "look"})
  defp call_of({id, :named, _}), do: call(id, "Agent", %{name: "w1"})
  defp call_of({id, :stop, target}), do: call(id, "TaskStop", %{task_id: target})

  # A `Bash` call's result names its task when it runs on in the background, as an `Agent`'s does.
  defp results_of({id, kind, task}) when kind in [:bg, :fg],
    do: [result(id, %{backgroundTaskId: task}), result(id, %{})]

  defp results_of({id, kind, task}) when kind in [:agent, :named] do
    [
      result(id, %{status: "async_launched", agentId: task}),
      result(id, %{status: "completed", agentId: task, totalTokens: 5}),
      result(id, %{})
    ]
  end

  defp results_of({id, :stop, _}), do: [result(id, %{})]

  defp notices_of({_, :stop, _}), do: []
  defp notices_of({id, kind, task}) when kind in [:bg, :fg], do: [notice(task, id)]
  # "tu9" is the `SendMessage` call that resumed it.
  defp notices_of({id, _agent, task}),
    do: [notice(task, id), notice(task, "tu9"), notice_of_no_call(task)]

  defp notice_of_no_call(task),
    do:
      "<task-notification><task-id>#{task}</task-id><status>completed</status></task-notification>"

  defp queued(text),
    do: line(%{type: "attachment", attachment: %{type: "queued_command", prompt: text}})

  defp line_gen(calls) do
    msg = member_of(~w(m1 m2 m3))
    uuid = member_of(~w(r1 r2 r3 r4))
    notices = [notice("T9", "tu8") | Enum.flat_map(calls, &notices_of/1)]

    prompt =
      member_of([
        user("go on"),
        user("And this? [delivery m-1]"),
        queued("q [delivery m-3]"),
        line(%{type: "system", subtype: "turn_duration", durationMs: 900}),
        boundary(),
        summary()
      ])

    told =
      bind(member_of(notices), fn text ->
        member_of([user(text), user(text <> " [delivery m-2]"), queued(text)])
      end)

    one_of([
      one_of([prompt, told]),
      bind(
        {msg, uuid, member_of(["end_turn", nil]), member_of(["Done.", "More.", " "])},
        fn {m, u, stop, t} -> constant(assistant(m, u, stop, [text(t)])) end
      ),
      bind({msg, uuid, member_of(calls)}, fn {m, u, c} ->
        constant(assistant(m, u, nil, [call_of(c)]))
      end),
      bind(member_of(calls), &member_of(results_of(&1)))
    ])
  end

  # The lines from `cuts` cut into chunks, each `{from, bytes}`.
  defp chunks(lines, cuts) do
    cuts = MapSet.new(cuts)

    {chunks, last, _from, _at} =
      lines
      |> Enum.with_index()
      |> Enum.reduce({[], [], 0, 0}, fn {l, i}, {done, cur, from, at} ->
        cur = [l | cur]
        at = at + byte_size(l)

        if MapSet.member?(cuts, i),
          do: {[{from, IO.iodata_to_binary(Enum.reverse(cur))} | done], [], at, at},
          else: {done, cur, from, at}
      end)

    last = IO.iodata_to_binary(Enum.reverse(last))
    Enum.reverse(done_with(chunks, last, lines))
  end

  defp done_with(chunks, "", _lines), do: chunks

  defp done_with(chunks, last, lines),
    do: [{IO.iodata_length(lines) - byte_size(last), last} | chunks]

  # Folds the chunks, the place stored and read back before each; each closed turn with the
  # report's turn known right after the chunk that closed it.
  defp fold(chunks, stored?) do
    Enum.reduce(chunks, {Fold.place(@mark), []}, fn {from, bytes}, {place, closed} ->
      place =
        if stored?,
          do: elem({:ok, _} = Fold.place_from_binary(Fold.place_binary(place)), 1),
          else: place

      {place, now} = Fold.fold_place(place, bytes, from, &marks/1)
      {place, closed ++ Enum.map(now, &{&1, place.at})}
    end)
  end

  # The rule over the whole text: a turn of its own told is closed and after the report's turn.
  # A turn is known by its index, not by its reply's uuid: two turns may end with a line of one
  # uuid (F-887).
  defp told_whole(turn, i, chain) do
    turn.closed and turn.own and i > 0 and chain.at != nil and i > chain.at and
      is_binary(turn.uuid)
  end

  # Why a turn before the report's is never told: it is the chain's progress (F-834's new-3).
  # The uuids are counted, so a line that ends two of these turns has to be there twice.
  defp not_progress(turns, chain) do
    before =
      for {t, i} <- Enum.with_index(turns),
          t.closed and (i == 0 or t.own) and (chain.at == nil or i < chain.at),
          is_binary(t.uuid),
          do: t.uuid

    before -- Enum.map(chain.progress, & &1.uuid)
  end

  defp told_place(turn, at),
    do: turn.own and turn.i > 0 and at != nil and turn.i > at and is_binary(turn.uuid)

  defp text(_whole, %{reply: nil}), do: nil

  defp text(whole, %{reply: r}) do
    {:ok, text} = Fold.reply_text(binary_part(whole, r.from, r.to - r.from), r.uuid)
    text
  end

  property "a place folded in chunks answers what the whole text does, after every chunk" do
    check all calls <- calls_gen(),
              before <- list_of(line_gen(calls), max_length: 4),
              lines <- list_of(line_gen(calls), max_length: 24),
              cuts <- list_of(integer(0..30), max_length: 8),
              max_runs: 500 do
      lines = before ++ [brief() | lines]
      whole = IO.iodata_to_binary(lines)

      from_mark =
        binary_part(whole, IO.iodata_length(before), byte_size(whole) - IO.iodata_length(before))

      turns = Fold.turns(from_mark, &marks/1)
      {:ok, chain} = Fold.reply_to(whole, @mark)

      {place, closed} = fold(chunks(lines, cuts), true)
      {unstored, unstored_closed} = fold(chunks(lines, cuts), false)
      assert {place.at, closed} == {unstored.at, unstored_closed}

      all = Enum.map(closed, &elem(&1, 0)) ++ [Fold.open_turn(place)]
      assert length(all) == length(turns)

      for {t, w} <- Enum.zip(all, turns) do
        assert {t.marks, t.own, t.uuid} == {w.marks, w.own, w.uuid}
        assert text(whole, t) == w.text
      end

      # The report's turn: final once a later turn closed it, else the whole text's is open too.
      if place.at,
        do: assert(place.at == chain.at),
        else: assert(chain.at in [nil, length(turns) - 1])

      assert not_progress(turns, chain) == []

      # A turn's class at its close is its class in the whole text.
      for {{t, at}, w} <- Enum.zip(closed, turns),
          do: assert(told_place(t, at) == told_whole(w, t.i, chain), inspect({t, at, chain}))
    end
  end

  # F-1096: a reading that goes on with the bytes written since, each read cut at any byte, answers
  # after each what the whole text does, whichever ends are asked, and holds the seam it is read on by.
  property "a reading that grows answers what the whole text does, after every read" do
    ends = member_of([[], [["m-1"]], [["m-2"], ["m-3", "x"]], [["b-1"], ["m-1"], ["gone"]]])

    check all calls <- calls_gen(),
              before <- list_of(line_gen(calls), max_length: 4),
              lines <- list_of(line_gen(calls), max_length: 24),
              cuts <- list_of(integer(0..4_000), max_length: 8),
              ends <- ends,
              max_runs: 500 do
      whole = IO.iodata_to_binary(before ++ [brief() | lines])
      cuts = for(c <- cuts, c < byte_size(whole), do: c) ++ [byte_size(whole)]

      Enum.reduce(Enum.sort(cuts), Fold.reading(@mark), fn cut, reading ->
        reading = Fold.read_on(reading, binary_part(whole, reading.to, cut - reading.to))
        text = binary_part(whole, 0, cut)

        assert Fold.reply(reading, ends) == Fold.reply_to(text, @mark, ends)
        assert reading.at == Fold.marked_at(text, @mark)

        if at = reading.at do
          from_mark = binary_part(text, at, cut - at)
          assert Fold.turns(reading) == Fold.turns(from_mark, &marks/1)
        end

        size = min(reading.to, 64)
        assert reading.seam == binary_part(text, reading.to - size, size)
        reading
      end)
    end
  end

  # What a reading keeps would else refer to the megabytes it was decoded from.
  test "a reading refers to none of the bytes it read" do
    reply = assistant("m1", "r1", "end_turn", [text(String.duplicate("Done. ", 100))])
    large = result("tu1", %{content: String.duplicate("y", 1_000_000)})

    open =
      assistant("m2", "r2", nil, [call("tu2", "Bash", %{command: String.duplicate("x", 99)})])

    bytes = IO.iodata_to_binary([brief(), reply, large, user("go on"), reply, large, open])
    reading = Fold.read_on(Fold.reading(@mark), bytes)

    assert %{at: 0, closed: [_]} = reading
    assert Enum.all?(binaries(reading), &(:binary.referenced_byte_size(&1) < 10_000))
  end

  defp binaries(term) when is_binary(term), do: [term]
  defp binaries(term) when is_map(term), do: term |> Map.to_list() |> binaries()
  defp binaries(term) when is_tuple(term), do: term |> Tuple.to_list() |> binaries()
  defp binaries(term) when is_list(term), do: Enum.flat_map(term, &binaries/1)
  defp binaries(_term), do: []

  # F-887: found by the property with `--seed 664048`, and cut to its fewest lines.
  test "a turn after the report is told, though its reply repeats a progress turn's line" do
    bg = assistant("m1", "r1", nil, [call("tu1", "Bash", %{run_in_background: true})])
    reply = assistant("m1", "r2", "end_turn", [text("Done.")])
    wake = user(notice("T1", "tu1"))
    lines = [brief(), bg, reply, wake, wake, reply, user("go on")]
    whole = IO.iodata_to_binary(lines)

    # The brief's turn ended with the command open: progress. The first notice's turn is the
    # report's: it has no text, so the chain's last reply stands (F-943). The second's is a turn
    # of its own after it.
    {:ok, chain} = Fold.reply_to(whole, @mark)
    assert %{at: 1, reply: "Done.", outside: nil, progress: [%{uuid: "r2"}]} = chain
    turns = Fold.turns(whole, &marks/1)
    assert not_progress(turns, chain) == []

    for cut <- 0..(length(lines) - 1) do
      {%{at: 1}, closed} = fold(chunks(lines, [cut]), true)
      told = for {t, at} <- closed, do: told_place(t, at)
      assert told == [false, false, true]

      assert told ==
               for({w, i} <- Enum.with_index(Enum.drop(turns, -1)), do: told_whole(w, i, chain))
    end
  end

  # F-943 (`Delegate.tla`'s AbsorbedReports): a person's turn goes by while the brief's command
  # runs, and the command ends inside the next one, which closes the chain. For every cut.
  test "a turn outside the chain that the work ended in is the report's, in chunks too" do
    bg = [call("tu1", "Bash", %{command: "x", run_in_background: true})]

    lines = [
      brief(),
      assistant("m1", "r1", nil, bg),
      result("tu1", %{backgroundTaskId: "T1"}),
      assistant("m2", "r2", "end_turn", [text("The tests run.")]),
      user("Hello?"),
      assistant("m3", "r3", "end_turn", [text("Still here.")]),
      user("And now?"),
      line(%{
        type: "attachment",
        attachment: %{type: "queued_command", prompt: notice("T1", "tu1")}
      }),
      assistant("m4", "r4", "end_turn", [text("They passed.")]),
      user("Thanks.")
    ]

    assert {:ok, %{at: 2, reply: "The tests run.", outside: "They passed."}} =
             Fold.reply_to(IO.iodata_to_binary(lines), @mark)

    for cut <- 0..(length(lines) - 1), stored? <- [false, true] do
      assert {%{at: 2, chain: nil}, [_, _, _]} = fold(chunks(lines, [cut]), stored?)
    end
  end

  # F-914 (`Reply.tla`'s ReportArrives): the brief's turn, a turn of its own and a message's turn,
  # each compacted before its reply. Both folds, at the end of each line and for every cut.
  test "a turn compacted before its reply goes on, and its reply is its own" do
    made = assistant("m1", "r0", nil, [call("tu1", "Bash", %{command: "make"})])
    compacted = [boundary(), summary()]
    ended = line(%{type: "system", subtype: "turn_duration", durationMs: 900})

    lines =
      [brief(), made, result("tu1", %{})] ++
        compacted ++
        [assistant("m2", "r1", "end_turn", [text("Done.")]), ended, user(notice("T9", "tu9"))] ++
        compacted ++
        [assistant("m3", "r2", "end_turn", [text("It passed.")]), user("Green? [delivery m-1]")] ++
        compacted ++ [assistant("m4", "r3", "end_turn", [text("Yes.")])]

    expected = [
      %{marks: ["b-1"], own: false, uuid: "r1", text: "Done."},
      %{marks: [], own: true, uuid: "r2", text: "It passed."},
      %{marks: ["m-1"], own: false, uuid: "r3", text: "Yes."}
    ]

    whole = IO.iodata_to_binary(lines)
    turns = Fold.turns(whole, &marks/1)
    assert Enum.map(turns, &Map.take(&1, [:marks, :own, :uuid, :text])) == expected

    # Compacted and with no reply yet, the brief's turn is open: no settle finds an end there.
    {:ok, chain} = Fold.reply_to(IO.iodata_to_binary(Enum.take(lines, 5)), @mark)
    assert %{reply: nil, closed: false, ended: false, at: nil} = chain

    {:ok, chain} = Fold.reply_to(IO.iodata_to_binary(Enum.take(lines, 7)), @mark)
    assert %{reply: "Done.", closed: false, ended: true, at: 0} = chain
    assert {:ok, %{reply: "Done.", closed: true, at: 0}} = Fold.reply_to(whole, @mark)

    for n <- 1..length(lines), cut <- 0..(n - 1) do
      read = Enum.take(lines, n)
      bytes = IO.iodata_to_binary(read)
      {place, closed} = fold(chunks(read, [cut]), true)
      all = Enum.map(closed, &elem(&1, 0)) ++ [Fold.open_turn(place)]

      assert Enum.map(all, &{&1.marks, &1.own, &1.uuid, text(bytes, &1)}) ==
               Enum.map(Fold.turns(bytes, &marks/1), &{&1.marks, &1.own, &1.uuid, &1.text})

      # The report's turn is closed by the notice's line, the eighth, and by nothing before it.
      assert place.at == if(n >= 8, do: 0)
    end
  end

  # Between two turns the summary joins the one that ended: it ends no chain and begins no turn.
  test "a compaction between two turns changes neither" do
    bg = assistant("m1", "r1", nil, [call("tu1", "Bash", %{run_in_background: true})])
    wait = assistant("m1", "r1", "end_turn", [text("Started.")])
    done = assistant("m2", "r2", "end_turn", [text("Finished.")])
    ended = line(%{type: "system", subtype: "turn_duration", durationMs: 900})
    first = [brief(), bg, result("tu1", %{backgroundTaskId: "T1"}), wait, ended]
    last = [user(notice("T1", "tu1")), done, ended]
    after_it = [user("And now? [delivery m-1]")]
    plain = IO.iodata_to_binary(first ++ last ++ after_it)
    compacted = [boundary(), summary()]
    lines = first ++ compacted ++ last ++ compacted ++ after_it
    whole = IO.iodata_to_binary(lines)

    assert Fold.reply_to(whole, @mark) == Fold.reply_to(plain, @mark)
    assert {:ok, %{reply: "Finished.", ended: true, at: 1}} = Fold.reply_to(whole, @mark)
    assert Fold.turns(whole, &marks/1) == Fold.turns(plain, &marks/1)

    for cut <- 0..(length(lines) - 1) do
      {place, closed} = fold(chunks(lines, [cut]), true)
      assert place.at == 1
      assert [%{i: 0, uuid: "r1"}, %{i: 1, uuid: "r2"}] = Enum.map(closed, &elem(&1, 0))
      assert %{i: 2, marks: ["m-1"]} = Fold.open_turn(place)
    end
  end

  test "a chain whose work stays open across a cut ends where the whole text's does" do
    bg =
      assistant("m1", "r1", nil, [call("tu1", "Bash", %{command: "x", run_in_background: true})])

    done = assistant("m1", "r1", "end_turn", [text("Started.")])
    wake = user(notice("T1", "tu1"))
    late = assistant("m2", "r2", "end_turn", [text("Finished.")])
    next = user("And now? [delivery m-1]")
    reply = assistant("m3", "r3", "end_turn", [text("Yes.")])
    lines = [brief(), bg, result("tu1", %{backgroundTaskId: "T1"}), done, wake, late, next, reply]

    for cut <- 0..(length(lines) - 2) do
      {place, closed} = fold(chunks(lines, [cut]), true)
      # The first turn ended with the command open: progress. The notice's turn is the report's.
      assert place.at == 1
      assert [%{i: 0}, %{i: 1, uuid: "r2"}] = Enum.map(closed, &elem(&1, 0))
      assert %{i: 2, marks: ["m-1"], uuid: "r3"} = Fold.open_turn(place)
    end
  end

  # The property meets this seldom: a cut between a stop and its result, with the task still open.
  test "a stop whose result comes after a cut ends its task" do
    stop = fn target ->
      assistant("m1", "r1", nil, [call("tu2", "TaskStop", %{task_id: target})])
    end

    bash = call("tu1", "Bash", %{command: "x", run_in_background: true})

    for {started, result, target} <- [
          {bash, %{backgroundTaskId: "T1"}, "T1"},
          {call("tu1", "Agent", %{name: "w1"}), %{status: "async_launched", agentId: "a1"}, "w1"}
        ] do
      lines = [
        brief(),
        assistant("m1", "r1", nil, [started]),
        result("tu1", result),
        stop.(target),
        result("tu2", %{}),
        assistant("m2", "r2", "end_turn", [text("Done.")]),
        user("go on")
      ]

      assert {:ok, %{at: 0, reply: "Done."}} = Fold.reply_to(IO.iodata_to_binary(lines), @mark)

      for cut <- 0..(length(lines) - 1),
          do: assert({%{at: 0}, [_]} = fold(chunks(lines, [cut]), true))
    end
  end

  test "a reply's bytes are its API message's lines, and another reply there is not read" do
    first = assistant("m1", "r0", nil, [text("Part one.")])
    last = assistant("m1", "r1", "end_turn", [text("Part two.")])
    bytes = brief() <> first <> last
    {place, []} = Fold.fold_place(Fold.place(@mark), bytes, 0, &marks/1)
    %{reply: %{from: from, to: to}} = Fold.open_turn(place)
    assert {from, to} == {byte_size(brief()), byte_size(bytes)}

    assert {:ok, "Part one.\n\nPart two."} =
             Fold.reply_text(binary_part(bytes, from, to - from), "r1")

    assert :not_read = Fold.reply_text(binary_part(bytes, from, to - from), "r9")
  end

  test "a place's stored bytes are read back only as a place" do
    assert {:refused, :bad_place} = Fold.place_from_binary("not a term")
    assert {:refused, :bad_place} = Fold.place_from_binary(:erlang.term_to_binary(%{a: 1}))
    version = Fold.place_version()
    bad = :erlang.term_to_binary({version, %{a: 1}})
    assert {:refused, :bad_place} = Fold.place_from_binary(bad)
    place = Fold.place(@mark)
    assert {:ok, ^place} = Fold.place_from_binary(Fold.place_binary(place))
  end

  # A place stored by another build of the fold may hold folds of another shape, which a map
  # update in the fold would raise on, at every settle. It is refused, and read again from its
  # mark.
  test "a place another version stored is refused" do
    place = Fold.place(@mark)
    other = :erlang.term_to_binary({Fold.place_version() + 1, place})
    assert {:refused, :other_version} = Fold.place_from_binary(other)
  end

  # The shape of a stored place: its keys, nested ones too, with every part a place can hold
  # filled. A change of it fails here until `@place_version` is raised and the shape's hash
  # below is set to the new one.
  test "what a stored place holds changes only with its version" do
    lines = [
      brief(),
      assistant("m1", "r1", nil, [call("tu1", "Bash", %{command: "x", run_in_background: true})]),
      result("tu1", %{backgroundTaskId: "T1"}),
      assistant("m1", "r1", nil, [call("tu2", "Agent", %{name: "w1", description: "look"})]),
      result("tu2", %{status: "async_launched", agentId: "a1"}),
      assistant("m1", "r1", nil, [call("tu3", "TaskStop", %{task_id: "T9"})]),
      assistant("m1", "r1", nil, [call("tu4", "Bash", %{command: "make"})]),
      assistant("m2", "r2", "end_turn", [text("Started.")]),
      assistant("m3", "r3", nil, [text("And")])
    ]

    {place, []} = fold(chunks(lines, [3]), true)
    work = place.chain.fold

    # Every part of the chain's work is filled: a command, a subagent, two calls, a stop.
    sizes = Enum.map([work.shells, work.subagents, work.inputs, work.stops], &map_size/1)
    assert sizes == [1, 1, 2, 1]
    assert %{fold: %{message: %{}}, reply: %{}} = place.turn

    # Raise the version with the hash: a place of the old shape is then read again from its mark.
    assert {Fold.place_version(), :erlang.phash2(shape(place))} == {5, 93_704_484}
  end

  defp shape(%{} = map) do
    if Enum.all?(Map.keys(map), &is_atom/1),
      do: Map.new(map, fn {k, v} -> {k, shape(v)} end),
      else: map |> Map.values() |> shape()
  end

  defp shape(list) when is_list(list),
    do: list |> Enum.map(&shape/1) |> Enum.uniq() |> Enum.sort()

  defp shape(_leaf), do: :leaf
end
