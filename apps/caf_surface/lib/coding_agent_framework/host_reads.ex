defmodule CodingAgentFramework.HostReads do
  @moduledoc """
  What the instance reads on another host (F-891, unit 11): a page of an agent's conversation, a file of
  its worktree, and bytes of its transcript or of the end of its event log. The instance asks over the link
  (`CodingAgentFramework.Link.Reads`), and the node reads and answers. Functions of both sides, and no
  process. `model/tla/LinkRead.tla` has the rules of the question.

  - A question names an agent and the fence of its run. The node answers it from its own row of that
    run, which names the account, the session and the worktree. It looks at a path only after that.
    So a read reaches no file of another run, and of no agent that the node does not have.
  - An agent that ended is read as before, as long as its host has its row and its files.
  - A question is refused at once when the link is down. Nothing waits for a host that is off.
  - Neither side stores or logs what was read.

  **Bounds.** A question waits at most 5 s, and so do several together (`all/4`). One host has 4 places for
  pages, 2 for files and 2 for bytes, and a question that finds none is refused at once. A file's part has
  at most 128 KiB, and bytes are at most 16 KiB and one more. An answer over 256 KiB
  (`Link.Reads.longest/0`) is refused with `:too_large`, and never cut.

  | A page's option | Default | At most |
  |---|---|---|
  | `limit:` | 100 entries, 8 with `subagents: true` | 100 |
  | `max_bytes:`, of each transcript file | 64 KiB | 128 KiB |

  The defaults are measured, so that a usual page fits (F-891's note of unit 11a has the sizes). A line
  longer than `max_bytes:` is an entry with no text, `subtype: "unread_line"`. A page can still be too
  large, as with many long texts of subagents. **After `:too_large`, ask again with the same cursor and
  half the `limit:`**, down to 1. No entry is lost by it, since the refused page moved no cursor.

  **Limits.** A page has no `show.*` widgets of the app's `widget_rules`. A page goes over the link in
  Erlang's own form, so both hosts must know its words. One that a newer release made can be refused with
  `:other_release`.

  **Why there is no answer.** Each reason is data, so an app can write its own words. `text/2` has the
  framework's.

  | Reason | What it means |
  |---|---|
  | `{:refused, {:host_off, host, since}}` | no word of the host since `since`, in ms (nil: not known) |
  | `{:refused, {:host_cut, host}}` | the link is down, and not for long |
  | `{:refused, {:host_removed, host}}` | a person removed the host |
  | `{:refused, {:host_busy, host}}` | each place of that kind is taken |
  | `{:refused, {:other_release, host}}` | the host's release does not know this read, or this one not its answer |
  | `{:refused, {:old_run, host}}` | the host has no such run of the agent |
  | `{:refused, :too_large}` | ask again with half the `limit:` |
  | `{:unknown, {:late, host}}` | no answer came within the 5 s |
  | `{:unknown, {:host_cut, host}}` | the link was cut after the question was sent |
  | `{:unknown, {:read_failed, host}}` | the read failed there |
  | `{:unknown, :starting}`, `{:unknown, :given_up}` | the start still waits for its host, or was given up |

  Any other refusal is the read's own, as it is for an agent on this host.
  """

  alias CodingAgentFramework.{Link, Sessions, Transcripts, WorktreeFile}

  @page "transcript"
  @file_part "file"
  @raw "bytes"
  @within 5_000
  # The node's reader ends first, so its own word can still come.
  @reader 4_500
  # The most entries of a page and bytes of a file, and what is asked for when the app names none.
  @entries 100
  @bytes 131_072
  @default_bytes 65_536
  # Each may be a result of 20,000 characters, and more files make more of them.
  @default_with_subagents 8
  # What the tools show at once, and one more, which tells them of a line that is longer.
  @raw_bytes 16_385
  @page_keys ~w(entries next older reset queue file compaction)a

  # Every refusal of a read that a node may name, by its word in the answer.
  @words Map.new(
           ~w(no_file no_worktree outside_worktree not_a_file changed unknown_session not_followed)a,
           &{Atom.to_string(&1), &1}
         )
  # Every reason of the table in the module's doc.
  @reasons Map.new(
             ~w(host_off host_cut host_removed host_busy other_release old_run too_large late)a ++
               ~w(read_failed starting given_up)a,
             &{Atom.to_string(&1), &1}
           )
  @keys Map.new(~w(from before limit max_bytes path offset)a, &{Atom.to_string(&1), &1})

  @type part :: (:heard | :reads -> {:ok, pid} | {:refused, term} | {:unknown, term})
  @type run :: %{host: String.t(), agent: String.t(), fence: integer}
  @typedoc """
  A question of `all/4`. The bytes of a `"transcript"` begin at an offset or are its last ones. Those of
  the `"events"` are always the last ones.
  """
  @type question ::
          {:page, keyword} | {:bytes, String.t(), non_neg_integer | {:last, pos_integer}}

  @doc "What an instance may ask a host: the `asks:` of its `CodingAgentFramework.Link.Reads`."
  @spec asks :: map
  def asks do
    %{
      @page => %{places: 4, wait: false},
      @file_part => %{places: 2, wait: false},
      @raw => %{places: 2, wait: false}
    }
  end

  @doc """
  What a node answers: the `answers:` of its `CodingAgentFramework.Link.Reads`. `row` gives the node's
  row of an agent, or nil. `page` reads a page of that row's conversation with the options of
  `CodingAgentFramework.Transcripts.conversation/3`, and adds its `compaction`. `bytes` reads `"transcript"`
  or `"events"` of that row, as `CodingAgentFramework.Transcripts.text/5` does.
  """
  @spec answers(
          (String.t() -> map | nil),
          (map, keyword -> term),
          (map, String.t(), non_neg_integer | {:last, pos_integer}, keyword -> term)
        ) :: map
  def answers(row, page, bytes) do
    %{
      @page => fn of -> with({:ok, row} <- run(row, of), do: said(page.(row, page_opts(of)))) end,
      @file_part => fn of -> with({:ok, row} <- run(row, of), do: said(file_at(row, of))) end,
      @raw => fn of -> with({:ok, row} <- run(row, of), do: said(raw(row, of, bytes))) end
    }
  end

  defp run(row, %{"agent" => agent, "fence" => fence}) when is_integer(fence) do
    row = row.(agent)

    if Sessions.Orders.fence(row) == fence,
      do: {:ok, row},
      else: {:refused, %{why: "old_run"}}
  end

  defp page_opts(of) do
    opts = [from: of["from"], before: of["before"], subagents: of["subagents"] == true]
    opts ++ [limit: of["limit"], max_bytes: of["max_bytes"], timeout: @reader]
  end

  defp file_at(row, of), do: own_file(row, of["path"], offset: of["offset"], limit: of["limit"])

  # The event log is read to its end, so it is cut here.
  defp raw(row, of, bytes) do
    with {:ok, from} <- raw_from(of),
         {:ok, %{bytes: read, from: at}} <-
           bytes.(row, of["of"], from, max: @raw_bytes, timeout: @reader),
         do: {:ok, %{bytes: binary_part(read, 0, min(byte_size(read), @raw_bytes)), from: at}}
  end

  defp raw_from(%{"last" => n}) when is_integer(n) and n > 0,
    do: {:ok, {:last, min(n, @raw_bytes)}}

  # Not of the event log: from an offset, all of it that follows would be read.
  defp raw_from(%{"of" => "transcript", "from" => n}) when is_integer(n) and n >= 0, do: {:ok, n}
  defp raw_from(_of), do: {:refused, {:bad, :from}}

  @doc """
  A part of a file in the worktree of an agent of this host, by its row
  (`CodingAgentFramework.WorktreeFile.read/3`). A row that never had a worktree has none.

      iex> CodingAgentFramework.HostReads.own_file(%{cwd: nil}, "a.txt", [])
      {:refused, :no_worktree}
  """
  @spec own_file(map, String.t(), keyword) :: {:ok, map} | {:refused, WorktreeFile.refusal()}
  def own_file(%{cwd: cwd}, path, opts) when is_binary(cwd),
    do: WorktreeFile.read(cwd, path, opts)

  def own_file(_row, _path, _opts), do: {:refused, :no_worktree}

  # A reason that has no word here may hold a path of this host, so the instance reads that it failed.
  defp said({:ok, %{bytes: bytes} = part}), do: {:ok, %{part | bytes: Base.encode64(bytes)}}
  defp said({:ok, page}), do: {:ok, %{page: page |> :erlang.term_to_binary() |> Base.encode64()}}
  defp said({:refused, {:bad, key}}), do: {:refused, %{why: "bad", key: key}}
  defp said({:refused, {:file, word}}), do: {:refused, %{why: "file", word: word}}

  defp said({:refused, why}) when is_atom(why) do
    word = Atom.to_string(why)
    {:refused, %{why: if(is_map_key(@words, word), do: word, else: "failed")}}
  end

  defp said(_), do: {:refused, %{why: "failed"}}

  @doc """
  A page of the conversation of an agent on another host, and the options that it was read with. `part`
  gives a process of that host's link (`CodingAgentFramework.Link.Hosts.part/3`). `opts` are `from:`,
  `before:`, `subagents:`, `limit:` and `max_bytes:`. The table above has the defaults of the last two, and
  the most that is asked for.
  """
  @spec page(part, run, keyword) :: {:ok, map, keyword} | {:refused, term} | {:unknown, term}
  def page(part, run, opts), do: page(part, run, opts, @within)

  defp page(part, run, opts, within) do
    subagents = Keyword.get(opts, :subagents, false)
    entries = if subagents == true, do: @default_with_subagents, else: @entries

    opts = [
      from: opts[:from],
      before: opts[:before],
      subagents: subagents,
      limit: most(Keyword.get(opts, :limit, entries), @entries),
      max_bytes: most(Keyword.get(opts, :max_bytes, @default_bytes), @bytes)
    ]

    with {:ok, answer} <- ask(part, @page, run, opts, within),
         {:ok, page} <- opened(answer, run.host),
         do: {:ok, page, opts}
  end

  defp most(n, bound) when is_integer(n), do: min(n, bound)
  defp most(other, _bound), do: other

  # The node's own words, and never a new atom.
  defp opened(%{"page" => text}, host) do
    page = text |> Base.decode64!() |> :erlang.binary_to_term([:safe])

    if is_map(page) and Enum.all?(@page_keys, &is_map_key(page, &1)),
      do: {:ok, page},
      else: {:refused, {:other_release, host}}
  rescue
    ArgumentError -> {:refused, {:other_release, host}}
  end

  @doc "A part of a file in the worktree of an agent on another host, as `own_file/3` answers it."
  @spec file(part, run, String.t(), keyword) :: {:ok, map} | {:refused, term} | {:unknown, term}
  def file(part, run, path, opts) do
    offset = Keyword.get(opts, :offset, 0)
    limit = Keyword.get(opts, :limit, WorktreeFile.longest())

    with {:ok, %{"bytes" => bytes, "size" => size, "at" => at}} <-
           ask(part, @file_part, run, [path: path, offset: offset, limit: limit], @within),
         do: {:ok, %{bytes: Base.decode64!(bytes), size: size, at: at}}
  end

  @doc """
  The answers to several questions about one run of an agent on another host, in their order. All have the
  fence of `run`, so no two answers are of two runs. A run that the host does not have any more is
  `:old_run` in the place of its answer.

  All of them together wait at most 5 s: each has what the ones before it left. They go one after the
  other. After an answer that says why the host itself gives none (off, cut, removed, busy or late),
  the rest are not asked and have the same reason.

  A page's answer is `{:ok, page}`, with the widgets of its options `widgets:` and `app_widgets:`
  (`CodingAgentFramework.Transcripts.with_widgets/2`). That of bytes is `{:ok, %{bytes: bytes, from: from}}`,
  where `from` is the offset that was read at. Past the file's end there are no bytes, and a read from the
  same offset gets what is written there later. An offset can lie inside a character, whose rest then
  comes first.

  `clock` gives the time in ms.

      [{:ok, %{entries: entries}}, {:ok, %{bytes: bytes, from: from}}] =
        HostReads.all(part, run, [{:page, limit: 10}, {:bytes, "events", {:last, 16_384}}])
  """
  @spec all(part, run, [question], (-> integer)) :: [
          {:ok, map} | {:refused, term} | {:unknown, term}
        ]
  def all(part, run, questions, clock \\ fn -> System.monotonic_time(:millisecond) end) do
    until = clock.() + @within

    {answers, _} =
      Enum.map_reduce(questions, nil, fn
        question, nil ->
          answer = one(part, run, question, until - clock.())
          {answer, if(of_host?(answer), do: answer)}

        _question, silent ->
          {silent, silent}
      end)

    answers
  end

  defp one(_part, run, _question, left) when left <= 0, do: {:unknown, {:late, run.host}}

  defp one(part, run, {:page, opts}, left) do
    with {:ok, page, read} <- page(part, run, opts, left),
         do: Transcripts.with_widgets(page, Keyword.merge(opts, read))
  end

  defp one(part, run, {:bytes, of, from}, left) do
    from = with n when is_integer(n) <- from, do: {:from, n}

    with {:ok, %{"bytes" => bytes, "from" => at}} <- ask(part, @raw, run, [from, of: of], left),
         do: {:ok, %{bytes: Base.decode64!(bytes), from: at}}
  end

  defp of_host?({:refused, {:host_off, _host, _since}}), do: true

  defp of_host?({_, {why, _host}}), do: why in [:host_cut, :host_removed, :host_busy, :late]

  defp of_host?(_answer), do: false

  defp ask(part, kind, %{host: host} = run, of, within) do
    of = Map.merge(Map.new(of), %{agent: run.agent, fence: run.fence})

    case part.(:reads) do
      {:ok, reads} -> reads |> Link.Reads.ask(kind, of, within) |> answer(host, part)
      {:refused, why} -> no_part(why, host)
      {:unknown, _} -> {:refused, {:host_cut, host}}
    end
  end

  defp answer({:ok, _} = ok, _host, _part), do: ok
  defp answer({:refused, :no_link}, host, part), do: silent(host, part)
  defp answer({:refused, :no_reads}, host, _part), do: {:refused, {:host_cut, host}}
  defp answer({:refused, :busy}, host, _part), do: {:refused, {:host_busy, host}}
  defp answer({:refused, :unknown_read}, host, _part), do: {:refused, {:other_release, host}}
  defp answer({:refused, {:too_large, _, _}}, _host, _part), do: {:refused, :too_large}
  defp answer({:refused, {:said, map}}, host, _part), do: refusal(map, host)
  defp answer({:unknown, {:timeout, _}}, host, _part), do: {:unknown, {:late, host}}
  defp answer({:unknown, _}, host, _part), do: {:unknown, {:host_cut, host}}

  defp refusal(%{"read" => "too_large"}, _host), do: {:refused, :too_large}
  defp refusal(%{"why" => "old_run"}, host), do: {:refused, {:old_run, host}}
  defp refusal(%{"why" => "file", "word" => word}, _host), do: {:refused, {:file, word}}

  defp refusal(%{"why" => "bad", "key" => key}, _host) when is_map_key(@keys, key),
    do: {:refused, {:bad, @keys[key]}}

  defp refusal(%{"why" => word}, _host) when is_map_key(@words, word),
    do: {:refused, @words[word]}

  defp refusal(_map, host), do: {:unknown, {:read_failed, host}}

  @doc """
  Why the link of `host` carries nothing now: `host_off`, `host_cut` or `host_removed` of the table above. The
  instance counts it itself (`CodingAgentFramework.Link.Heard`), so a host that is off costs no wait.
  """
  @spec silent(String.t(), part) :: {:refused, tuple}
  def silent(host, part) do
    with {:ok, heard} <- part.(:heard), {:ok, now} <- Link.Heard.read(heard) do
      case now do
        %{state: :removed} -> {:refused, {:host_removed, host}}
        %{state: :unheard, since: since} -> {:refused, {:host_off, host, since}}
        _ -> {:refused, {:host_cut, host}}
      end
    else
      {:refused, why} -> no_part(why, host)
      {:unknown, _} -> {:refused, {:host_cut, host}}
    end
  end

  # The link's processes ended for good, or the config has no such host any more.
  defp no_part({:ended, _last, at}, host), do: {:refused, {:host_off, host, at}}
  defp no_part(:unknown_host, host), do: {:refused, {:host_off, host, nil}}
  defp no_part(_, host), do: {:refused, {:host_cut, host}}

  @doc """
  What a person reads in place of a conversation or a file, for an answer of
  `CodingAgentFramework.conversation/3` or `CodingAgentFramework.read_file/4` that is in the table above,
  or nil for any other. `now` is the time in ms.

      iex> alias CodingAgentFramework.HostReads
      iex> HostReads.text({:refused, {:host_off, "mac", 1_798_466_520_000}}, 1_798_467_240_000)
      "The host mac has not been connected since 2026-12-28 14:02 UTC (12 min). What you asked " <>
        "for is on that host, so it can't be shown now. The agent may still be working there."
      iex> HostReads.text({:refused, {:host_removed, "mac"}}, 0)
      "The host mac was removed, so what this agent wrote there can't be read."
      iex> HostReads.text({:refused, :unknown_agent}, 0)
      nil
  """
  @spec text({:refused | :unknown, term}, integer) :: String.t() | nil
  def text({:refused, {:host_off, host, since}}, now) do
    "The host #{host} #{off(since, now)}. What you asked for is on that host, so it can't be " <>
      "shown now. The agent may still be working there."
  end

  def text({:refused, {:host_cut, host}}, _now) do
    "There is no connection to the host #{host} just now, and a new one is being made. " <>
      "What you asked for is on that host, so it can't be shown yet."
  end

  def text({:refused, {:host_removed, host}}, _now),
    do: "The host #{host} was removed, so what this agent wrote there can't be read."

  def text({:refused, {:host_busy, host}}, _now),
    do: "Too many reads of the host #{host} are open at once. Try again."

  def text({:refused, {:other_release, host}}, _now),
    do: "The host #{host} runs another release of the app, so this can't be shown yet."

  def text({:refused, {:old_run, host}}, _now),
    do: "The host #{host} does not have this run of the agent, so there is nothing to show."

  def text({:refused, :too_large}, _now),
    do: "This part is too large to be sent from the agent's host at once. Ask for a smaller one."

  def text({:unknown, {:late, host}}, _now),
    do: "The host #{host} did not answer within #{div(@within, 1000)} s. Try again."

  def text({:unknown, {:host_cut, host}}, _now),
    do: "The connection to the host #{host} was cut during the read. Try again."

  def text({:unknown, {:read_failed, host}}, _now),
    do: "The read failed on the host #{host}. Its log may say why."

  def text({:unknown, :starting}, _now),
    do: "This agent's start still waits for its host, so there is nothing to show yet."

  def text({:unknown, :given_up}, _now),
    do: "The start of this agent on another host was given up, so there is nothing to show."

  def text(_answer, _now), do: nil

  @doc """
  The words of `text/2` for an answer of the tools `look` and `transcript`, or nil. `json` is the answer as
  `CodingAgentFramework.MCP.json/1` writes it.
  A `look` has a reason in the place of each part that it could not read, and the first one is said.

      iex> alias CodingAgentFramework.HostReads
      iex> HostReads.words(%{"refused" => ["host_removed", "mac"]}, 0)
      "The host mac was removed, so what this agent wrote there can't be read."
      iex> late = %{"unknown" => ["late", "mac"]}
      iex> HostReads.words(%{"ok" => %{"entries" => [], "events" => late}}, 0)
      "The host mac did not answer within 5 s. Try again."
      iex> HostReads.words(%{"ok" => %{"entries" => []}}, 0)
      nil
  """
  @spec words(map, integer) :: String.t() | nil
  def words(%{"ok" => %{} = parts}, now),
    do: Enum.find_value(~w(entries events transcript), &no_words(parts[&1], now))

  def words(json, now), do: no_words(json, now)

  defp no_words(%{"refused" => why}, now), do: text({:refused, reason(why)}, now)
  defp no_words(%{"unknown" => why}, now), do: text({:unknown, reason(why)}, now)
  defp no_words(_read, _now), do: nil

  defp reason([word | of]) when is_map_key(@reasons, word),
    do: List.to_tuple([@reasons[word] | of])

  defp reason(word) when is_map_key(@reasons, word), do: @reasons[word]
  defp reason(_other), do: nil

  defp off(nil, _now), do: "is not connected"

  defp off(since, now) do
    at = since |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M")
    "has not been connected since #{at} UTC (#{long(div(now - since, 60_000))})"
  end

  defp long(min) when min < 60, do: "#{max(min, 0)} min"
  defp long(min) when min < 48 * 60, do: "#{div(min, 60)} h"
  defp long(min), do: "#{div(min, 24 * 60)} days"
end
