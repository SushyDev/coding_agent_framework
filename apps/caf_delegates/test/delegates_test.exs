defmodule CodingAgentFramework.DelegatesTest.Interval do
  @moduledoc false
  # A stand-in `Transcripts` reads on an interval, or `Delegates` refuses it (F-877). The real one
  # answers its interval from its table, so a stand-in makes that table with nothing else in it.
  def stated do
    table = :ets.new(CodingAgentFramework.Transcripts.Offsets, [:set, :protected])
    true = :ets.insert(table, {:interval, 3_600_000})
    :ok
  end
end

defmodule CodingAgentFramework.DelegatesTest.HeldTranscripts do
  @moduledoc false
  # Plays `Transcripts` for a settle's walk (F-344): the one read of all rows (F-927) finds
  # nothing new at once, but while armed the next `text`, which each running row's step asks for
  # itself, is held and announced to the test, which releases it unanswered. A row's step whose
  # text was not read asks for it once more (its report, then its later turns): that one is not
  # held, so each hold is another row's. Every other read answers unknown.
  use GenServer

  def start_link(test), do: GenServer.start_link(__MODULE__, test)

  # Answers the held text, and holds the next one when `again`.
  def release(standin, again), do: GenServer.call(standin, {:release, again})

  @impl true
  def init(test) do
    :ok = CodingAgentFramework.DelegatesTest.Interval.stated()
    {:ok, %{test: test, hold: true, held: nil, row: nil}}
  end

  @impl true
  def handle_call({:release, again}, _from, s) do
    if s.held, do: GenServer.reply(s.held, {:unknown, :stand_in})
    {:reply, :ok, %{s | hold: again, held: nil}}
  end

  def handle_call({:by, _deadline, {:read, _sessions}}, _from, s),
    do: {:reply, {:ok, %{ids: [], failed: []}}, s}

  def handle_call({:by, _deadline, {:text, row, _, _}}, from, %{hold: true, row: last} = s)
      when row != last do
    send(s.test, {:holding, self()})
    {:noreply, %{s | hold: false, held: from, row: row}}
  end

  def handle_call(_read, _from, s), do: {:reply, {:unknown, :stand_in}, s}
end

defmodule CodingAgentFramework.DelegatesTest.SlowStream do
  @moduledoc false
  # Plays `Stream` on a loaded host (F-355; F-344's new-2, where a lone read took 6.6 s): a
  # `read` is announced to the test and held past every caller's 5 s, never answered. The rows
  # come from the real `Stream`, or are held as well once the test says so.
  use GenServer

  def start_link({stream, test}), do: GenServer.start_link(__MODULE__, {stream, test})

  def hold_rows(standin), do: GenServer.call(standin, :hold_rows)

  @impl true
  def init({stream, test}), do: {:ok, %{stream: stream, test: test, rows: true}}

  @impl true
  def handle_call(:hold_rows, _from, s), do: {:reply, :ok, %{s | rows: false}}

  def handle_call(:read, _from, s) do
    send(s.test, {:stream_read, self()})
    {:noreply, s}
  end

  def handle_call(:rows, _from, %{rows: false} = s), do: {:noreply, s}
  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.stream, request), s}
end

defmodule CodingAgentFramework.DelegatesTest.FrozenStream do
  @moduledoc false
  # Plays a `Stream` whose rows lag its log (F-355's new-2): once frozen, `rows` answers the
  # real `Stream`'s rows as they were then, as a fold one interval old would. Every other call,
  # a stop's read of its session's log among them, goes to the real `Stream`.
  use GenServer

  def start_link(stream), do: GenServer.start_link(__MODULE__, stream)

  def freeze(standin), do: GenServer.call(standin, :freeze)

  @impl true
  def init(stream), do: {:ok, %{stream: stream, rows: nil}}

  @impl true
  def handle_call(:freeze, _from, s),
    do: {:reply, :ok, %{s | rows: GenServer.call(s.stream, :rows)}}

  def handle_call(:rows, _from, %{rows: {:ok, _} = rows} = s), do: {:reply, rows, s}
  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.stream, request), s}
end

defmodule CodingAgentFramework.DelegatesTest.DeafStream do
  @moduledoc false
  # Plays, for `Mailbox` alone, a `Stream` that takes no write once told so (F-1077): a row that
  # wakes stays `queued`. Every other call goes to the real `Stream`.
  use GenServer

  def start_link(stream), do: GenServer.start_link(__MODULE__, stream)

  def deafen(standin), do: GenServer.call(standin, :deafen)

  @impl true
  def init(stream), do: {:ok, %{stream: stream, deaf: false}}

  @impl true
  def handle_call(:deafen, _from, s), do: {:reply, :ok, %{s | deaf: true}}

  def handle_call({:write, _, _, _}, _from, %{deaf: true} = s),
    do: {:reply, {:refused, :stand_in}, s}

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.stream, request), s}
end

defmodule CodingAgentFramework.DelegatesTest.LateReplays do
  @moduledoc false
  # Plays, for `Mailbox` alone, a `Stream` that has not read the last replays yet (F-919): between
  # `hold` and `let_go`, a message whose replay the real `Stream` read since `hold` still reads as
  # `:writing`. So `Mailbox` keeps it `sending`, however many passes it makes.
  use GenServer

  def start_link(stream), do: GenServer.start_link(__MODULE__, stream)

  def hold(standin), do: GenServer.call(standin, :hold)
  def let_go(standin), do: GenServer.call(standin, :let_go)

  @impl true
  def init(stream), do: {:ok, %{stream: stream, read: nil}}

  @impl true
  def handle_call(:hold, _from, s) do
    {:ok, %{rows: rows}} = GenServer.call(s.stream, :rows)
    read = for row <- rows, {uuid, %{state: :delivered}} <- row.messages, do: uuid
    {:reply, :ok, %{s | read: read}}
  end

  def handle_call(:let_go, _from, s), do: {:reply, :ok, %{s | read: nil}}

  def handle_call(:rows, _from, %{read: read} = s) when is_list(read) do
    {:ok, %{rows: rows} = answer} = GenServer.call(s.stream, :rows)
    {:reply, {:ok, %{answer | rows: Enum.map(rows, &late(&1, read))}}, s}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.stream, request), s}

  defp late(row, read) do
    messages =
      Map.new(row.messages, fn
        {uuid, %{state: :delivered} = m} ->
          {uuid, if(uuid in read, do: m, else: %{m | state: :writing, result: nil})}

        other ->
          other
      end)

    %{row | messages: messages}
  end
end

defmodule CodingAgentFramework.DelegatesTest.RetryingStream do
  @moduledoc false
  # Plays a `Stream` whose session retries the API all the time (F-893): once armed, each ask
  # for the rows first writes a retry line with `append` and has the real `Stream` read it. So a
  # retry comes between any two reads of the rows. `tries/1` answers how many it wrote.
  use GenServer

  def start_link(stream), do: GenServer.start_link(__MODULE__, stream)

  def arm(standin, append), do: GenServer.call(standin, {:arm, append})
  def tries(standin), do: GenServer.call(standin, :tries)

  @impl true
  def init(stream), do: {:ok, %{stream: stream, append: nil, tries: 0}}

  @impl true
  def handle_call({:arm, append}, _from, s), do: {:reply, :ok, %{s | append: append}}
  def handle_call(:tries, _from, s), do: {:reply, s.tries, s}

  def handle_call(:rows, _from, %{append: append} = s) when is_function(append) do
    append.(s.tries + 1)
    {:ok, _} = CodingAgentFramework.Stream.read(s.stream)
    {:reply, GenServer.call(s.stream, :rows), %{s | tries: s.tries + 1}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.stream, request), s}
end

defmodule CodingAgentFramework.DelegatesTest.BudgetTranscripts do
  @moduledoc false
  # Plays `Transcripts` for a settle's row budget (F-355; F-344's new-1): the one read of all
  # rows (F-927) finds nothing new. Each `text`, which a running row's step asks for itself, is
  # announced with its session; the first is held and never answered, so its row's step can only
  # end by its budget. Every other read answers unknown at once.
  use GenServer

  def start_link(test), do: GenServer.start_link(__MODULE__, test)

  @impl true
  def init(test) do
    :ok = CodingAgentFramework.DelegatesTest.Interval.stated()
    {:ok, %{test: test, held: false}}
  end

  @impl true
  def handle_call({:by, _deadline, {:read, _sessions}}, _from, s),
    do: {:reply, {:ok, %{ids: [], failed: []}}, s}

  def handle_call({:by, _deadline, {:text, {_account, session}, _, _}}, _from, s) do
    send(s.test, {:read, session, self()})
    if s.held, do: {:reply, {:unknown, :stand_in}, s}, else: {:noreply, %{s | held: true}}
  end

  def handle_call(_read, _from, s), do: {:reply, {:unknown, :stand_in}, s}
end

defmodule CodingAgentFramework.DelegatesTest.SilentTranscripts do
  @moduledoc false
  # Plays a `Transcripts` whose host answers no chunk (F-839), as a loaded one may: the one read
  # of all rows (F-927) finds nothing new. A finished row's chunk is read in the caller by this
  # reader's programs, and the `sh` given names the file and never ends, so every row's read
  # runs out of what it is given.
  use GenServer

  def start_link(programs), do: GenServer.start_link(__MODULE__, programs)

  @impl true
  def init(programs) do
    {:ok, paths} = CodingAgentFramework.Programs.take(programs, [:sh, :tail, :head, :wc])
    table = :ets.new(CodingAgentFramework.Transcripts.Offsets, [:set, :protected])

    reader = %{
      host: programs.host,
      programs: paths,
      timeout: CodingAgentFramework.TestHost.scaled(5_000)
    }

    true = :ets.insert(table, [{:interval, 3_600_000}, {:reader, reader}])
    {:ok, nil}
  end

  @impl true
  def handle_call({:by, _deadline, {:read, _sessions}}, _from, s),
    do: {:reply, {:ok, %{ids: [], failed: []}}, s}

  def handle_call(_read, _from, s), do: {:reply, {:unknown, :stand_in}, s}
end

defmodule CodingAgentFramework.DelegatesTest.HeldMailbox do
  @moduledoc false
  # Plays `Mailbox` for a settle's idle pass (F-360; F-355's new-1): while armed, the next
  # `open_to` read is held and announced to the test, which releases it. Of a running row only
  # the idle pass asks it, for a row whose notice is due (F-927). Every other call goes to the
  # real `Mailbox`.
  use GenServer

  def start_link({mailbox, test}), do: GenServer.start_link(__MODULE__, {mailbox, test})

  # Answers the held read with no row open, and holds the next `open_to` read when `again`.
  def release(standin, again), do: GenServer.call(standin, {:release, again})

  @impl true
  def init({mailbox, test}), do: {:ok, %{mailbox: mailbox, test: test, hold: true, held: nil}}

  @impl true
  def handle_call({:release, again}, _from, s) do
    if s.held, do: GenServer.reply(s.held, {:ok, []})
    {:reply, :ok, %{s | hold: again, held: nil}}
  end

  def handle_call({:open_to, to, :waking}, from, %{hold: true} = s) do
    send(s.test, {:holding_open, to, self()})
    {:noreply, %{s | hold: false, held: from}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.mailbox, request, 30_000), s}
end

defmodule CodingAgentFramework.DelegatesTest.HeldSeatNotice do
  @moduledoc false
  # Plays `Mailbox` for a seat's refusal (F-842): every call and cast goes to the real `Mailbox`
  # but the first notice of a seat not granted, which it holds unanswered, never passes on, and
  # names to the test. So that notice is stored only by a later call.
  use GenServer

  def start_link({mailbox, test}), do: GenServer.start_link(__MODULE__, {mailbox, test})

  @impl true
  def init({mailbox, test}), do: {:ok, %{mailbox: mailbox, test: test, held: nil}}

  @impl true
  def handle_call({:notify, _, _, "seat:" <> _ = key, _, _, _, _, _}, from, %{held: nil} = s) do
    send(s.test, {:holding, key})
    {:noreply, %{s | held: from}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.mailbox, request, 30_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.mailbox, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesTest.HeldClaim do
  @moduledoc false
  # Plays `Acts` for an end's late claim (F-842): every call and cast goes to the real `Acts`,
  # but a claim of an end is held unanswered, with its request, and named to the test. On
  # `release/1` the held requests go to the real `Acts` as they were sent, late, and the test
  # gets the answers. Each held one is answered to its caller too, who gave up on it by then.
  # From then on, claims go on at once.
  use GenServer

  def start_link({acts, test}), do: GenServer.start_link(__MODULE__, {acts, test})

  def release(standin), do: GenServer.call(standin, :release)

  @impl true
  def init({acts, test}), do: {:ok, %{acts: acts, test: test, held: [], released: false}}

  @impl true
  def handle_call(:release, _from, s) do
    answers =
      for {from, request} <- Enum.reverse(s.held) do
        answer = GenServer.call(s.acts, request, 30_000)
        GenServer.reply(from, answer)
        answer
      end

    {:reply, answers, %{s | held: [], released: true}}
  end

  def handle_call({:claim, %{act: "end"}, _, deadline} = request, from, %{released: false} = s) do
    send(s.test, {:holding_claim, deadline})
    {:noreply, %{s | held: [{from, request} | s.held]}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.acts, request, 30_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.acts, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesTest.LateMarkMailbox do
  @moduledoc false
  # Plays a `Mailbox` that has not marked the row of an end yet, though its turn may be over
  # (F-975): until `mark/1` it answers each notice's row with the status it was started with, and
  # it counts those asks. Every other request goes to the real `Mailbox`.
  use GenServer

  def start_link({mailbox, status}), do: GenServer.start_link(__MODULE__, {mailbox, status})
  def mark(standin), do: GenServer.call(standin, :mark)
  def asks(standin), do: GenServer.call(standin, :asks)

  @impl true
  def init({mailbox, status}),
    do: {:ok, %{mailbox: mailbox, status: status, marked: false, asks: 0}}

  @impl true
  def handle_call(:mark, _from, s), do: {:reply, :ok, %{s | marked: true}}
  def handle_call(:asks, _from, s), do: {:reply, s.asks, s}

  def handle_call(request, _from, s) do
    answer = GenServer.call(s.mailbox, request, 30_000)
    ask? = is_tuple(request) and elem(request, 0) == :notices
    s = if ask?, do: update_in(s.asks, &(&1 + 1)), else: s
    {:reply, if(ask? and not s.marked, do: unmarked(answer, s.status), else: answer), s}
  end

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.mailbox, request)
    {:noreply, s}
  end

  defp unmarked({:ok, rows}, status), do: {:ok, Enum.map(rows, &%{&1 | status: status})}
  defp unmarked(unread, _status), do: unread
end

defmodule CodingAgentFramework.DelegatesTest.UnansweredMailbox do
  @moduledoc false
  # Plays a `Mailbox` that does not answer one kind of request, which it tells the test of. Every
  # other one goes to the real `Mailbox`.
  use GenServer

  def start_link({mailbox, kind, test}),
    do: GenServer.start_link(__MODULE__, {mailbox, kind, test})

  @impl true
  def init(s), do: {:ok, s}

  @impl true
  def handle_call(request, _from, {_mailbox, kind, test} = s)
      when is_tuple(request) and elem(request, 0) == kind do
    send(test, {:unanswered, kind})
    {:reply, {:unknown, :stand_in}, s}
  end

  def handle_call(request, _from, {mailbox, _kind, _test} = s),
    do: {:reply, GenServer.call(mailbox, request, 30_000), s}

  @impl true
  def handle_cast(request, {mailbox, _kind, _test} = s) do
    GenServer.cast(mailbox, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesTest.StoringMailbox do
  @moduledoc false
  # Plays `Mailbox` for a seat pass (F-654): once armed, the next `stored_after` read is
  # answered as the real `Mailbox` answers it, but first `store` runs, so its row is stored
  # during the pass, after the read. Every other call and cast goes to the real `Mailbox`.
  use GenServer

  def start_link(mailbox), do: GenServer.start_link(__MODULE__, mailbox)

  def arm(standin, store), do: GenServer.call(standin, {:arm, store})

  @impl true
  def init(mailbox), do: {:ok, %{mailbox: mailbox, store: nil}}

  @impl true
  def handle_call({:arm, store}, _from, s), do: {:reply, :ok, %{s | store: store}}

  def handle_call({:stored_after, _} = request, _from, %{store: store} = s)
      when is_function(store) do
    answer = GenServer.call(s.mailbox, request, 30_000)
    store.()
    {:reply, answer, %{s | store: nil}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.mailbox, request, 30_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.mailbox, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesTest.HeldStop do
  @moduledoc false
  # Plays `Sessions` for an own end's stop (F-437): every call goes to the real `Sessions`, but
  # the first stop is held and announced to the test, which answers it unknown when it says so.
  use GenServer

  def start_link({sessions, test}), do: GenServer.start_link(__MODULE__, {sessions, test})

  def unknown(standin), do: GenServer.call(standin, :unknown)

  @impl true
  def init({sessions, test}), do: {:ok, %{sessions: sessions, test: test, held: nil, armed: true}}

  @impl true
  def handle_call(:unknown, _from, s) do
    GenServer.reply(s.held, {:unknown, :stand_in})
    {:reply, :ok, %{s | held: nil}}
  end

  def handle_call({{:stop, name, _, _, _, _, _}, _steps}, from, %{armed: true} = s) do
    send(s.test, {:stop_held, name})
    {:noreply, %{s | held: from, armed: false}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.sessions, request, 60_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.sessions, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesTest.PassedStop do
  @moduledoc false
  # Plays `Sessions` for an own end's stop (F-952): the first stop is held and announced to the
  # test, which passes it on to the real `Sessions` when it says so. The answer is the real one's,
  # or, when that process dies under the call, what `Sessions.stop/3` answers then. Every other
  # call goes to the real `Sessions`, which `to/2` replaces after a restart.
  use GenServer

  def start_link({sessions, test}), do: GenServer.start_link(__MODULE__, {sessions, test})

  def pass(standin), do: GenServer.call(standin, :pass)
  def to(standin, sessions), do: GenServer.call(standin, {:to, sessions})

  @impl true
  def init({sessions, test}), do: {:ok, %{sessions: sessions, test: test, held: nil, armed: true}}

  @impl true
  def handle_call({:to, sessions}, _from, s), do: {:reply, :ok, %{s | sessions: sessions}}

  def handle_call(:pass, _from, %{held: {from, request}, sessions: sessions} = s) do
    test = s.test

    Task.start(fn ->
      answer = call(sessions, request)
      send(test, {:passed, answer})
      GenServer.reply(from, answer)
    end)

    {:reply, :ok, %{s | held: nil}}
  end

  def handle_call({{:stop, name, _, _, _, _, _}, _steps} = request, from, %{armed: true} = s) do
    send(s.test, {:stop_held, name})
    {:noreply, %{s | held: {from, request}, armed: false}}
  end

  # A later stop may wait long on its process, so no call waits behind another here.
  def handle_call(request, from, %{sessions: sessions} = s) do
    Task.start(fn -> GenServer.reply(from, call(sessions, request)) end)
    {:noreply, s}
  end

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.sessions, request)
    {:noreply, s}
  end

  defp call(sessions, request) do
    GenServer.call(sessions, request, 120_000)
  catch
    :exit, {:noproc, _} -> {:refused, :no_sessions}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end
end

defmodule CodingAgentFramework.DelegatesTest.HeldStart do
  @moduledoc false
  # Plays `Sessions` for a start under way (F-511): every call goes to the real `Sessions`, but
  # the first start is held, before Sessions writes its agent row, and announced to the test.
  # The test releases it to the real `Sessions`.
  use GenServer

  def start_link({sessions, test}), do: GenServer.start_link(__MODULE__, {sessions, test})

  def release(standin), do: GenServer.call(standin, :release, 60_000)

  @impl true
  def init({sessions, test}), do: {:ok, %{sessions: sessions, test: test, held: nil, armed: true}}

  @impl true
  def handle_call(:release, _from, %{held: {from, request}} = s) do
    GenServer.reply(from, GenServer.call(s.sessions, request, 60_000))
    {:reply, :ok, %{s | held: nil}}
  end

  def handle_call({{:start, name, _, _, _, _}, _timeout} = request, from, %{armed: true} = s) do
    send(s.test, {:start_held, name})
    {:noreply, %{s | held: {from, request}, armed: false}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.sessions, request, 60_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.sessions, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesTest.BusyStart do
  @moduledoc false
  # Plays `Sessions` for a start whose first write meets a busy store (F-757): the first `busy:`
  # starts are answered `store_busy` and make nothing, each announced to the test; every other
  # call goes to the real `Sessions`.
  use GenServer

  def start_link({sessions, test, busy}),
    do: GenServer.start_link(__MODULE__, %{sessions: sessions, test: test, busy: busy})

  @impl true
  def init(s), do: {:ok, s}

  @impl true
  def handle_call({{:start, name, _, _, _, _}, _timeout}, _from, %{busy: n} = s) when n > 0 do
    send(s.test, {:start_busy, name})
    {:reply, {:unknown, :store_busy}, %{s | busy: n - 1}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.sessions, request, 60_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.sessions, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesTest.HeldAnswer do
  @moduledoc false
  # Plays `Sessions` for a start whose answer comes late (F-620; F-592's new-4): every call goes
  # to the real `Sessions`, and so does the first start, but its answer is held once given and
  # announced to the test, which releases it. The delegate's turn may end meanwhile.
  use GenServer

  def start_link({sessions, test}), do: GenServer.start_link(__MODULE__, {sessions, test})

  def release(standin), do: GenServer.call(standin, :release)

  @impl true
  def init({sessions, test}), do: {:ok, %{sessions: sessions, test: test, held: nil, armed: true}}

  @impl true
  def handle_call(:release, _from, %{held: {from, answer}} = s) do
    GenServer.reply(from, answer)
    {:reply, :ok, %{s | held: nil}}
  end

  # The start runs in a process of its own, so this one serves every other call meanwhile.
  def handle_call({{:start, name, _, _, _, _}, _timeout} = request, from, %{armed: true} = s) do
    me = self()

    call = fn ->
      send(me, {:answered, name, from, GenServer.call(s.sessions, request, 60_000)})
    end

    spawn_link(call)
    {:noreply, %{s | armed: false}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.sessions, request, 60_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.sessions, request)
    {:noreply, s}
  end

  @impl true
  def handle_info({:answered, name, from, answer}, s) do
    send(s.test, {:answer_held, name, answer})
    {:noreply, %{s | held: {from, answer}}}
  end
end

defmodule CodingAgentFramework.DelegatesTest.OpenOnce do
  @moduledoc false
  # Plays `Mailbox` for an own end (F-437): every call goes to the real `Mailbox`, but once armed,
  # the first `open_to` read from a process other than `Delegates` itself (the end's task, just
  # before its stop) answers a row open, as a message queued in that moment would.
  use GenServer

  def start_link({mailbox, test}), do: GenServer.start_link(__MODULE__, {mailbox, test})

  def arm(standin, delegates), do: GenServer.call(standin, {:arm, delegates})

  @impl true
  def init({mailbox, test}), do: {:ok, %{mailbox: mailbox, test: test, delegates: nil}}

  @impl true
  def handle_call({:arm, delegates}, _from, s), do: {:reply, :ok, %{s | delegates: delegates}}

  def handle_call({:open_to, to, _status}, {pid, _}, %{delegates: d} = s)
      when is_pid(d) and pid != d do
    send(s.test, {:open_told, to})
    {:reply, {:ok, [0]}, %{s | delegates: nil}}
  end

  def handle_call(request, _from, s), do: {:reply, GenServer.call(s.mailbox, request, 30_000), s}

  @impl true
  def handle_cast(request, s) do
    GenServer.cast(s.mailbox, request)
    {:noreply, s}
  end
end

defmodule CodingAgentFramework.DelegatesTest do
  @moduledoc """
  `Delegates` with its brief and report in `Mailbox`, over a real `Sessions`, `Stream`,
  `Transcripts` and `Mailbox`, real dtach and tmux, a real git repository in this test's own
  directory, and the headless stand-in for Claude Code. Each test waits on rows and moves the
  test's clock instead of waiting for a deadline, and names the `Delegate.tla` steps it checks.
  """
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  @subject_stall_bound 60_000
  @subject_idle_bound 60_000
  @subject_far_idle_bound 600_000
  @subject_queue_wait 200
  @subject_seat_wait 300
  @subject_check_wait 500
  @subject_read_budget 1_000
  @subject_finished_budget 500

  alias CodingAgentFramework.{Accounts, Acts, Delegates, Grants, HeadlessStandIn, Holder, Logins}
  alias CodingAgentFramework.{Mailbox, Mover}
  alias CodingAgentFramework.{Scheduler, Sessions, SessionsSetup, Stream, Transcripts, Usage}
  alias CodingAgentFramework.ClaudeCLI.Options
  alias CodingAgentFramework.Delegates.{OnHost, Table, Turn, Work}
  alias CodingAgentFramework.HostSeats

  # A start granted its seat goes on as a call of Sessions, a real start of the stand-in, which
  # Delegates bounds by its own `@call`, 30 s. Two tests waited 10 s for it, failed on a loaded
  # macOS host, and passed there with this bound (F-838). The log does not show where the time
  # went, so this bound is the code's, not a measured one. A wait with it fails at once when the
  # start ends another way (`until_running/3`), so it hides no refused start.
  @started 30_000
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Store
  alias CodingAgentFramework.Sessions.Turn, as: SessionsTurn

  setup {SessionsSetup, :sessions}

  setup ctx do
    repo = Path.join(ctx.dir, "repo")
    git!(ctx, ["init", "-q", "-b", "main", repo])

    git!(ctx, [
      "-C",
      repo,
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@t",
      "commit",
      "-qm",
      "init",
      "--allow-empty"
    ])

    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    {:ok, file} = Accounts.usage_file(accounts, "work")
    File.mkdir_p!(Path.dirname(file))
    week = %{"seven_day" => %{"used_percentage" => 25, "resets_at" => 4_000_000_000}}
    File.write!(file, JSON.encode!(%{"rate_limits" => week}))
    db = Path.join(ctx.dir, "caf.db")
    usage = start_supervised!({Usage, accounts: accounts, host: "test", db: db})
    {:ok, _} = Usage.read(usage)

    transcripts =
      start_supervised!(
        {Transcripts, programs: programs(), accounts: ["work"], db: db, interval: 3_600_000}
      )

    fifo = Path.join(ctx.dir, "setup.fifo")
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])

    project = %{
      name: "app",
      repo: repo,
      trunk: "main",
      remote: nil,
      setup: [],
      setup_timeout: scaled(10_000),
      env: %{"HOME" => ctx.dir},
      branches: ~r/\Aunit\//,
      cap: 1
    }

    launch =
      SessionsSetup.headless(ctx, :on_message) |> Keyword.take([:claude, :env, :tool_timeout])

    opts = [
      host: "test",
      db: db,
      sessions_db: db,
      sessions: ctx.sessions,
      press: ctx.press,
      stream: ctx.stream,
      usage: usage,
      accounts: accounts,
      transcripts: transcripts,
      launch: launch,
      clock: fn -> Agent.get(ctx.clock, & &1) end,
      projects: %{
        "app" => project,
        "slow" => %{project | name: "slow", setup: [[program!(:cat), fifo]]}
      }
    ]

    {:ok, dtable} = Table.open(db)
    {:ok, mtable} = Mailbox.Table.open(db)
    {:ok, agents} = Agents.open(db, "test")
    tree = fn -> [%{name: "main", project: "app", parent: nil} | Agents.read_tree(agents)] end

    # The Mailbox reads each delegate's latest row, as the embedding app wires it (F-639).
    {:ok, work} = Work.open(db, db, "test")

    mail_stream =
      cond do
        ctx[:late_replays] -> start_supervised!({__MODULE__.LateReplays, ctx.stream})
        ctx[:deaf_stream] -> start_supervised!({__MODULE__.DeafStream, ctx.stream})
        true -> ctx.stream
      end

    mopts = [
      db: db,
      grants: Grants.new(tree),
      stream: mail_stream,
      sessions_db: db,
      host: "test",
      delegate: &Work.delegate(work, &1)
    ]

    mailbox = start_supervised!(Supervisor.child_spec({Mailbox, mopts}, id: :mailbox))
    opts = [{:mailbox, mailbox} | opts]
    delegates = start_supervised!(Supervisor.child_spec({Delegates, opts}, restart: :temporary))

    {:ok,
     delegates: delegates,
     dopts: opts,
     fifo: fifo,
     dtable: dtable,
     agents: agents,
     mailbox: mailbox,
     mopts: mopts,
     mtable: mtable}
  end

  # F-877: `moving/3` is what a settle walks. An ended agent's settled row is its history.
  test "the rows that may still move leave out an ended agent's settled row", ctx do
    row = fn name, fields ->
      start = %{host: "test", name: name, branch: "unit/#{name}", model: "opus", deadline: 0}
      id = Table.starting(ctx.dtable, Map.put(start, :brief_uuid, name))
      if fields != [], do: Table.update(ctx.dtable, id, fields)
      id
    end

    names = fn live -> for r <- Table.moving(ctx.dtable, "test", live), do: r.name end

    row.("taken", status: "finished", report: "taken")
    row.("unreported", status: "finished", report: "unreported")
    row.("refused", status: "refused")
    row.("waiting", status: "waiting")
    row.("owed", status: "finished", report: "held")
    row.("failed", status: "failed", report: "held")
    row.("running", status: "running")
    row.("starting", [])
    # An older row of a name is its history, whatever it says.
    row.("again", status: "running")
    row.("again", status: "finished", report: "taken")

    assert names.([]) == ~w(owed failed running starting)
    assert names.(~w(taken refused waiting)) == ~w(taken refused owed failed running starting)

    assert [%{name: "taken"}, %{name: "again", status: "finished"}] =
             Table.latest_among(ctx.dtable, "test", ~w(again taken none))

    assert Table.free_seats(ctx.dtable, "test") == []
    Table.update(ctx.dtable, row.("seat", status: "finished"), seat: "free")
    row.("later", status: "finished", seat: "free")
    row.("later", status: "running")
    assert [%{name: "seat"}] = Table.free_seats(ctx.dtable, "test")
  end

  test "a start's row comes first, its brief goes in once, and its result is the report", ctx do
    # StartAsked, Called, CallAnswered, InputWritten, StopHandled.
    assert {:refused, {:unknown_project, "web"}} = start(ctx, "web", "unit/one")
    assert {:refused, {:bad, :branch}} = start(ctx, "app", "main")

    assert {:ok, %{id: id, name: "app-unit-one", account: "work", brief_uuid: u}} =
             start(ctx, "app", "unit/one")

    # The brief is Mailbox's row, stored before the session, from the parent, under its uuid;
    # the agent row names the parent and the project.
    assert %{brief_uuid: ^u} = Table.get(ctx.dtable, id)
    assert %{kind: "delegate", parent: "main", project: "app"} = session_row(ctx, "app-unit-one")

    assert [%{uuid: ^u, kind: "brief", from_agent: "main", to_agent: "app-unit-one"}] =
             Enum.filter(rows(ctx), &(&1.kind == "brief"))

    # The cap counts a delegate until it ends: a finished one holds its report and its tree.
    # The start's answer wakes a settle (F-620), so the report may be read already: the row
    # holds as `:active` before that read and as `:busy_after_report` after it.
    assert {:refused, {:cap, 1, [%{name: "app-unit-one", why: why}]}} =
             start(ctx, "app", "unit/two")

    assert why in [:active, :busy_after_report]

    assert {:ok, %{report: "taken", text: text, taken_by: "result"}} =
             cue_until(ctx, id, &(&1.status == "finished"))

    assert text == "done #{u}"
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}"]

    # The report is the reply to the brief, and its row leaves running once, across a restart.
    assert {:ok, %{kind: "reply", from: "app-unit-one", to: "main", status: "queued"}} =
             Mailbox.answer_to(ctx.mailbox, u)

    delegates = restart(ctx)
    cue(ctx, delegates)
    assert [%{text: ^text}] = Enum.filter(rows(ctx), &(&1.reply_to == u))
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}"]
  end

  # F-642 (`Reply.tla`'s StaleNeverDelivered): the report names the head the delegate's worktree
  # has as it is handed to Mailbox, read through the app's `head:` with the worktree's path.
  test "a report names the head its worktree has as it goes", ctx do
    test = self()

    restart(ctx,
      head: fn path, timeout ->
        send(test, {:head, path, timeout})
        {:ok, "9f3c2a1b7d4e"}
      end
    )

    {:ok, %{id: id, brief_uuid: u}} = start(ctx, "app", "unit/one")
    {:ok, %{report: "taken"}} = cue_until(ctx, id, &(&1.status == "finished"))
    cwd = session_row(ctx, "app-unit-one").cwd
    assert_received {:head, ^cwd, timeout} when is_integer(timeout) and timeout > 0
    assert [%{kind: "reply", head: "9f3c2a1b7d4e"}] = Enum.filter(rows(ctx), &(&1.reply_to == u))
  end

  # Delegate.tla's StartAsked, CallerLate, Called past the deadline and CallAnswered (F-166):
  # RefusedHoldsNothing against a request that waited in Sessions' mailbox.
  test "a start's caller and its row wait at least as long as Sessions may take (F-901)", ctx do
    :ok = :sys.suspend(ctx.sessions)
    held = Task.async(fn -> start(ctx, "app", "unit/one") end)
    assert {:ok, _} = await(fn -> queued(ctx.sessions) end)
    [%{deadline: deadline}] = Table.latest(ctx.dtable, "test")
    wait = Delegates.start_wait(ctx.delegates)
    assert deadline == Agent.get(ctx.clock, & &1) + wait
    assert wait > Sessions.start_wait(30_000, %{project: %{setup_timeout: 1}})
    :ok = :sys.resume(ctx.sessions)
    assert {:ok, _} = Task.await(held, scaled(30_000))
  end

  test "a start Sessions takes past its caller's deadline is refused and makes nothing", ctx do
    :ok = :sys.suspend(ctx.sessions)
    late = Task.async(fn -> start(ctx, "app", "unit/one") end)
    assert {:ok, _} = await(fn -> queued(ctx.sessions) end)

    # The caller's deadline is the row's less its slack, 120 s: the row's own has not passed.
    [%{id: id, status: "starting", deadline: deadline}] = Table.latest(ctx.dtable, "test")
    tick(ctx, deadline - 120_000 - Agent.get(ctx.clock, & &1))
    :ok = :sys.resume(ctx.sessions)

    assert {:refused, :caller_gone} = Task.await(late, scaled(10_000))
    assert %{status: "refused"} = Table.get(ctx.dtable, id)
    assert session_row(ctx, "app-unit-one") == nil
    assert File.ls(Path.join(ctx.dir, "pids")) in [{:error, :enoent}, {:ok, []}]

    # Past the row's own deadline nothing more is made: the call is never made again.
    tick(ctx, 120_000)
    cue(ctx, current(ctx))
    assert %{status: "refused"} = Table.get(ctx.dtable, id)
    assert session_row(ctx, "app-unit-one") == nil
  end

  # F-505: a delegate whose agent row is still starting holds its seat, named as starting.
  test "a start past the cap names a starting delegate as its holder", ctx do
    agent = %{host: "test", name: "app-unit-one", kind: "delegate", parent: "main"}
    agent = Map.merge(agent, %{project: "app", role: "parent", account: "work", cwd: ctx.dir})
    deadline = Agent.get(ctx.clock, & &1) + 3_600_000
    agent = Map.merge(agent, %{session_id: nil, deadline: deadline, socket: "app-unit-one"})
    Sessions.Table.starting(ctx.table, agent)

    assert {:refused, {:cap, 1, [%{name: "app-unit-one", why: :starting}]}} =
             start(ctx, "app", "unit/two")
  end

  @commit String.duplicate("a", 40)

  # A Delegates that knows the host `mac`, which is as `more` says.
  defp with_host(ctx, more \\ %{}, base \\ nil) do
    mac = %{cap: 2, lend: ["work"], logged_in: ["work"], closed: nil}
    mac = Map.merge(mac, %{permission_mode: "manual", viewer: {200, 50}})
    mac = Map.merge(mac, more)
    test = self()

    on_host = %{
      host: fn name -> if name == "mac", do: {:ok, mac}, else: {:refused, {:no_node, name}} end,
      base:
        base ||
          fn "app" ->
            send(test, {:base, self()})
            {:ok, @commit}
          end,
      asked: &send(test, {:asked, &1})
    }

    Process.exit(current(ctx), :kill)
    # What a reader finds at the cue, on a connection of its own.
    notify = fn
      %{topic: "host_agents:" <> host} = cue ->
        {:ok, own} = HostSeats.open(ctx.dopts[:db])
        send(test, {:host_agents, host, HostSeats.Shown.read(own, host, cue[:ids] || :all)})

      _ ->
        :ok
    end

    opts = Keyword.merge(ctx.dopts, mailbox: mailbox(ctx), on_host: on_host, notify: notify)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    Process.put(:delegates, start_supervised!(child))
    {:ok, db} = HostSeats.open(ctx.dopts[:db])
    db
  end

  # The agent's row here is over, so its name is free. `Sessions` settles the gone process first, or it
  # would write its own status over this one.
  defp ended_here(ctx, name, status \\ "ended") do
    {:ok, id} =
      await(fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        row = session_row(ctx, name)
        if Sessions.Agents.free?(row), do: {:ok, row.id}, else: {:not_yet, row.status}
      end)

    Store.update(ctx.table, "agents", id, status: status)
  end

  defp over(db, id), do: [] = Store.transaction(db, fn -> HostSeats.stop(db, id, :now) end)

  @tag :on_host
  test "a start on another host waits there as its order, and holds its parent's cap", ctx do
    db = with_host(ctx)

    assert {:ok, %{start_id: id, name: "app-unit-one", host: "mac", account: "work"} = started} =
             start_with(ctx, host: "mac", effort: "high", meta: %{"role" => "build"})

    # The commit was found by the caller, not by Delegates.
    test = self()
    assert_receive {:base, ^test}
    assert_receive {:asked, "mac"}
    assert %{state: "waiting", parent: "main", branch: "unit/one"} = HostSeats.get(db, id)
    [[body]] = Store.query(db, "SELECT body FROM host_seats WHERE id = ?1", [id])
    first = %{"uuid" => started.brief_uuid, "text" => "Go."}

    assert %{"account" => "work", "model" => "opus", "effort" => "high", "first" => ^first} =
             body = JSON.decode!(body)

    assert %{"permission_mode" => "manual", "viewer" => [200, 50]} = body
    assert %{"meta" => %{"role" => "build"}} = body

    # It is no delegate of this host.
    assert Table.latest_of(ctx.dtable, "test", "app-unit-one") == nil
    assert session_row(ctx, "app-unit-one") == nil

    # The same start again is that one, and another parent's is not.
    brief = started.brief_uuid

    assert {:ok, %{start_id: ^id, already: true, brief_uuid: ^brief}} =
             start_with(ctx, host: "mac")

    assert {:refused, {:other_parent, "app-unit-one"}} =
             Delegates.start_delegate(current(ctx), "x", "app", "unit/one", "opus", "Go.",
               host: "mac"
             )

    # Both directions of the cap, and the name, here.
    full = {:refused, {:cap, 1, [%{name: "app-unit-one", why: :waiting}]}}
    assert start(ctx, "app", "unit/two") == full

    assert Delegates.start_delegate(current(ctx), "main", "app", "unit/two", "opus", "Go.",
             host: "mac"
           ) == full

    assert start(ctx, "app", "unit/one") == {:refused, {:taken, "mac"}}
    assert Table.latest_of(ctx.dtable, "test", "app-unit-one") == nil

    # Both are looked at before an account is, and before anything of an older start here ends.
    none = Keyword.put(ctx.dopts, :usable, fn _ -> {:refused, :no_login} end)
    with_host(%{ctx | dopts: none})
    assert start(ctx, "app", "unit/two") == full
    assert start(ctx, "app", "unit/one") == {:refused, {:taken, "mac"}}
  end

  # Its caller may have an unknown answer, and would read a refusal as "nothing started".
  @tag :on_host
  test "a repeated start on a host is the first one, whatever would refuse a new one", ctx do
    with_host(ctx)
    assert {:ok, %{start_id: id}} = start_with(ctx, host: "mac")
    assert_receive {:base, _}

    for more <- [
          %{quiet: {:until, 9_000}},
          %{held: "power off"},
          %{cap: nil},
          %{logged_in: []}
        ] do
      with_host(ctx, more)
      assert {:ok, %{start_id: ^id, already: true}} = start_with(ctx, host: "mac")
    end

    with_host(ctx)
    limit(ctx, 3_600)
    assert {:ok, %{start_id: ^id, already: true}} = start_with(ctx, host: "mac")
    refute_received {:base, _}
  end

  @tag :on_host
  test "a start stored while the same one looks for its commit is the first one", ctx do
    # The other call's start is stored meanwhile, and then the accounts reach their limit.
    base = fn "app" ->
      if Process.put(:looks, true) == nil do
        send(self(), {:first, start_with(ctx, host: "mac")})
        limit(ctx, 3_600)
      end

      {:ok, @commit}
    end

    db = with_host(ctx, %{}, base)
    second = start_with(ctx, host: "mac")
    assert_receive {:first, {:ok, %{start_id: id}}}
    assert {:ok, %{start_id: ^id, already: true}} = second
    assert %{state: "waiting"} = HostSeats.get(db, id)
  end

  @tag :on_host
  test "a start on a host ends what an earlier agent of its name never took, a repeat does not",
       ctx do
    db = with_host(ctx)
    left = fn text -> Mailbox.go_on(ctx.mailbox, "app-unit-one", text, Stream.uuid()) end
    status = fn id -> Mailbox.Table.get(ctx.mtable, id).status end
    {:ok, {:queued, old}} = left.("Of the agent before.")

    # A start that is refused ends nothing.
    two = [host: "mac"]

    assert {:ok, %{start_id: id}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/two", "opus", "Go.", two)

    assert {:refused, {:cap, 1, _}} = start_with(ctx, host: "mac")
    assert status.(old) == "queued"
    over(db, id)

    assert {:ok, %{start_id: id}} = start_with(ctx, host: "mac")
    assert status.(old) == "ended"

    {:ok, {:queued, new}} = left.("Of this one.")
    assert {:ok, %{start_id: ^id, already: true}} = start_with(ctx, host: "mac")
    assert status.(new) == "queued"
  end

  # The agent ended here, so its name was free for a start on a host. Its row of `Delegates` may still
  # ask for a resume, and nothing of one may be stored: its word would go to the agent on the host.
  @tag :on_host
  test "a killed delegate is not resumed here while a host has its name", ctx do
    db = with_host(ctx)
    hold(ctx)
    assert {:ok, %{id: id, brief_uuid: u}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    kill_delegate(ctx, id, [])

    # A settle fails the row of an ended agent by itself. One whose last start was refused is free too.
    ended_here(ctx, "app-unit-one", "refused")
    assert {:ok, %{start_id: there}} = start_with(ctx, host: "mac")

    assert {:ok, %{resumes: 0, text: text}} = cue_until(ctx, id, &(&1.status == "failed"))
    assert text =~ ~s({:taken, "mac"})
    assert [] = Enum.filter(rows(ctx), &(&1.kind == "resume"))
    assert %{state: "waiting"} = HostSeats.get(db, there)
  end

  @tag :on_host
  test "a delegate at a limit takes no word here while a host has its name", ctx do
    with_host(ctx)
    File.write!(Path.join(ctx.dir, "limit"), "1800000000")
    assert {:ok, %{id: id, name: name}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &(&1.gone and &1.last_result.api_error == "usage_limit_reached"))
    ended_here(ctx, name)
    assert {:ok, %{start_id: _}} = start_with(ctx, host: "mac")

    for resume <- [true, false] do
      assert {:refused, {:taken, "mac"}} =
               Delegates.go_on(current(ctx), name, "Go on.", "k", resume: resume)
    end

    assert [] = Enum.filter(rows(ctx), &(&1.kind == "resume"))
    assert %{status: "running", resume_uuid: nil} = Table.get(ctx.dtable, id)
  end

  @tag :on_host
  test "a parent resumes no delegate with a lost login here while a host has its name", ctx do
    lost = Keyword.put(ctx.dopts, :logged_out, told_lost())
    with_host(%{ctx | dopts: lost})
    File.write!(Path.join(ctx.dir, "logged_out"), "expired")
    assert {:ok, %{id: id, name: name}} = start(ctx, "app", "unit/one")
    assert {:ok, _} = cue_until(ctx, id, &(&1.status == "failed"))
    assert {:ok, %{logged_out: true}} = await(fn -> freed(ctx, name) end, scaled(10_000))
    ended_here(ctx, name)
    assert {:ok, %{start_id: _}} = start_with(ctx, host: "mac")

    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)

    assert {:refused, {:taken, "mac"}} =
             Delegates.fix(current(ctx), "main", name, :resume, state)

    assert [] = Enum.filter(rows(ctx), &(&1.kind == "resume"))
    assert %{status: "failed", resumes: 0} = Table.get(ctx.dtable, id)
  end

  @tag :on_host
  test "a name goes to another host once it is free here, and comes back", ctx do
    db = with_host(ctx)
    assert {:ok, %{start_id: id}} = start_with(ctx, host: "mac")
    over(db, id)
    refute HostSeats.home(db, "app-unit-one") == :here

    assert {:ok, %{id: row}} = start(ctx, "app", "unit/one")
    assert HostSeats.home(db, "app-unit-one") == :here
    assert {:refused, {:taken, :here}} = start_with(ctx, host: "mac")

    assert %{name: "app-unit-one"} = get(ctx, row)
  end

  @tag :on_host
  test "an ended agent that a move resumes here keeps its name from a host", ctx do
    with_host(ctx)

    agent = %{
      host: "test",
      name: "app-unit-one",
      role: "delegate",
      parent: "main",
      project: "app"
    }

    agent = Map.merge(agent, %{account: "work", session_id: "s1", socket: "app-unit-one"})
    id = Sessions.Table.starting(ctx.table, agent)
    Sessions.Table.update(ctx.table, id, status: "ended", move: "draining")
    assert {:refused, {:taken, :here}} = start_with(ctx, host: "mac")
    Sessions.Table.update(ctx.table, id, move: nil)
    assert {:ok, %{host: "mac"}} = start_with(ctx, host: "mac")
  end

  @tag :on_host
  test "an agent here holds its name and its parent's cap for a start on another host", ctx do
    with_host(ctx)
    agent = %{host: "test", name: "app-unit-one", kind: "delegate", parent: "main"}
    agent = Map.merge(agent, %{project: "app", role: "parent", account: "work", cwd: ctx.dir})
    deadline = Agent.get(ctx.clock, & &1) + 3_600_000
    agent = Map.merge(agent, %{session_id: nil, deadline: deadline, socket: "app-unit-one"})
    Sessions.Table.starting(ctx.table, agent)

    # No row of Delegates names it.
    assert {:refused, {:taken, :here}} = start_with(ctx, host: "mac")

    assert {:refused, {:cap, 1, [%{name: "app-unit-one", why: :starting}]}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/two", "opus", "Go.",
               host: "mac"
             )
  end

  @tag :on_host
  test "a start on another host cues its row there once it is stored", ctx do
    with_host(ctx)
    assert {:ok, _} = start_with(ctx, host: "mac")
    assert_received {:host_agents, "mac", [%{name: "app-unit-one", state: "starting"}]}
  end

  @tag :on_host
  test "a start here cues the row of the host that had the name", ctx do
    had_on_host(ctx)
    assert {:ok, %{id: _}} = start(ctx, "app", "unit/one")
    assert_received {:host_agents, "mac", [%{name: "app-unit-one", here: true}]}
  end

  @tag :on_host
  test "a resume here cues the row of the host that had the name, if any had", ctx do
    {db, _id} = had_on_host(ctx)
    test = self()
    given = %{host: nil, base: nil, asked: nil}
    {:ok, on_host} = OnHost.open(given, ctx.dopts[:db], &send(test, {:resumed, &1}))
    assert OnHost.resumes(on_host, db, "app-unit-one") == :ok
    assert_received {:resumed, %{topic: "host_agents:mac", ids: ["app-unit-one"]}}
    assert OnHost.resumes(on_host, db, "never-there") == :ok
    refute_received {:resumed, _}
  end

  @tag :on_host
  test "a write whose cue was lost with its process is cued by the next one's start", ctx do
    {db, id} = had_on_host(ctx)
    :ok = Store.update(db, "host_seats", id, reason: "uncued")
    refute_received {:host_agents, _, _}
    with_host(ctx)
    assert_receive {:host_agents, "mac", [%{name: "app-unit-one", why: "uncued"}]}, scaled(10_000)
  end

  # The agent's start on the mac is over, and its cue is read.
  defp had_on_host(ctx) do
    db = with_host(ctx)
    {:ok, %{start_id: id}} = start_with(ctx, host: "mac")
    over(db, id)
    assert_received {:host_agents, "mac", _}
    {db, id}
  end

  @tag :on_host
  test "a start that waits at a limit here makes the name one of here", ctx do
    db = with_host(ctx)
    assert {:ok, %{start_id: id}} = start_with(ctx, host: "mac")
    over(db, id)
    until = limit(ctx, 3_600)
    assert {:ok, %{waiting: ^until}} = start(ctx, "app", "unit/one")
    assert_received {:host_agents, "mac", [%{here: true}]}
    assert HostSeats.home(db, "app-unit-one") == :here
    assert {:refused, {:taken, :here}} = start_with(ctx, host: "mac")

    # The one account is at its limit on every host, and a start there does not wait for it.
    assert {:refused, {:allowance, ^until}} =
             Delegates.start_delegate(current(ctx), "y", "app", "unit/two", "opus", "Go.",
               host: "mac"
             )
  end

  @tag :on_host
  test "a start on another host is refused by the reason, before its commit is fetched", ctx do
    assert {:refused, {:no_node, "mac"}} = start_with(ctx, host: "mac")
    with_host(ctx)
    assert {:refused, {:no_node, "box"}} = start_with(ctx, host: "box")
    refute_received {:base, _}

    assert {:refused, {:not_on_a_host, :interactive}} =
             start_with(ctx, host: "mac", interactive: true)

    assert {:refused, {:not_on_a_host, :keep}} = start_with(ctx, host: "mac", keep: true)

    assert {:refused, {:bad_option, :add_dirs, :not_on_a_host}} =
             start_with(ctx, host: "mac", options: %{"add_dirs" => ["/a"]})

    refute_received {:asked, _}

    for {more, why} <- [
          {%{cap: nil}, {:no_cap, "mac"}},
          {%{lend: []}, :no_account},
          {%{logged_in: []}, {:none_usable, %{"work" => {:refused, {:not_logged_in, "mac"}}}}}
        ] do
      with_host(ctx, more)
      assert {:refused, ^why} = start_with(ctx, host: "mac")
    end
  end

  @tag :on_host
  test "a start on a host that is closed now is stored, and its answer says why it waits", ctx do
    for why <- [{:held, "power off"}, {:quiet, 9_000}, {:unknown, :busy}] do
      db = with_host(ctx, %{closed: why})
      assert {:ok, %{host: "mac", waits: ^why, start_id: id}} = start_with(ctx, host: "mac")
      assert_received {:asked, "mac"}
      assert %{state: "waiting", id: ^id} = HostSeats.newest(db, "mac", "app-unit-one")
      over(db, id)
    end

    with_host(ctx)
    assert {:ok, started} = start_with(ctx, host: "mac")
    refute is_map_key(started, :waits)
  end

  @tag :on_host
  test "the claim of a start here counts the hosts' agents in its own transaction", ctx do
    db = with_host(ctx)
    assert {:ok, %{start_id: id}} = start_with(ctx, host: "mac")
    who = {"app-unit-two", "main"}
    here = [{"app-unit-two", :new}]
    claim = fn cap -> Store.transaction(db, fn -> OnHost.claim(%{}, db, who, here, cap) end) end
    assert {:refused, {:cap, 1, [%{name: "app-unit-one", why: :waiting}]}} = claim.(1)
    assert claim.(2) == :ok
    # A refused claim leaves no row of the start.
    row = %{host: "test", name: "app-unit-two", branch: "unit/two", model: "opus", deadline: 0}
    row = Map.put(row, :brief_uuid, "u")
    assert Table.starting(db, row, fn _ -> {:refused, :no} end) == {:refused, :no}
    assert Table.latest_of(db, "test", "app-unit-two") == nil
    over(db, id)
    assert claim.(1) == :ok
  end

  # F-511 (F-505's new-1): a start whose call to Sessions is under way holds its parent's seat
  # before Sessions writes its agent row. Delegate.tla's CapHeld (config Delegate_Cap), which
  # Break_Delegate_CapSkipsStarting breaks as the code did.
  test "a start under way at Sessions holds its parent's seat", ctx do
    {standin, first} = start_held(ctx)

    assert {:refused, {:cap, 1, [%{name: "app-unit-one", why: :starting}]}} =
             start(ctx, "app", "unit/two")

    :ok = __MODULE__.HeldStart.release(standin)
    assert {:ok, %{name: "app-unit-one"}} = Task.await(first, scaled(30_000))
  end

  # F-511: the parent of a start under way at Sessions finds it as starting, and no other agent
  # does. With no parent on the start, its own parent was refused `:no_delegate`.
  test "a start under way at Sessions is its parent's to look at", ctx do
    {standin, first} = start_held(ctx)

    assert {:ok, %{status: "starting", offset: nil}} =
             Delegates.fix_state(current(ctx), "main", "app-unit-one")

    assert {:refused, {:no_delegate, "app-unit-one"}} =
             Delegates.fix_state(current(ctx), "other", "app-unit-one")

    :ok = __MODULE__.HeldStart.release(standin)
    assert {:ok, %{name: "app-unit-one"}} = Task.await(first, scaled(30_000))
  end

  # F-620 (`Delegate.tla`'s Wakes and StartedSettles; F-592's new-4): the delegate's turn ends,
  # and `Stream` folds its result, before its start's answer reaches `Delegates`. Nothing cues
  # `Delegates` after that answer: this test sends no cue, and no part here cues it. The
  # answer's own wake settles the row, so its report is read. Mailbox's take of it needs a cue
  # of Mailbox's, which is not this test's.
  test "a start whose turn ended before its answer is settled with no cue after it", ctx do
    standin = start_supervised!({__MODULE__.HeldAnswer, {ctx.sessions, self()}})
    delegates = restart(ctx, sessions: standin)

    first =
      Task.async(fn ->
        Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Review it.")
      end)

    assert_receive {:answer_held, "app-unit-one", {:ok, _}}, scaled(30_000)
    [%{id: id, status: "starting", brief_uuid: u}] = Table.latest(ctx.dtable, "test")
    stream_row(ctx, id, &match?({:result, _}, Stream.Fold.outcome(&1, u)))

    :ok = __MODULE__.HeldAnswer.release(standin)
    assert {:ok, %{id: ^id}} = Task.await(first, scaled(30_000))

    text = "done #{u}"

    assert {:ok, %{text: ^text, taken_by: "result"}} =
             row_when(ctx, id, &(&1.status == "finished"))
  end

  # Watchdog.tla's Retry (F-893): the log grows with each try, but a try is no progress, so the
  # bound runs on and the stall is told with the retry as its reason. A line of the turn's own
  # is progress: it ends the retry and starts the time again.
  test "a delegate that only retries the API is told as stalled, once, with the retry", ctx do
    restart(ctx, stall_bound: @subject_stall_bound)

    assert {:ok, %{id: id, name: name}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "retry")

    %{session: sid, retry_bytes: bytes} = stream_row(ctx, id, &is_map(&1.retrying))
    log = Path.join(Stream.dir(ctx.dir, sid), "events.jsonl")
    retry = %{type: "system", subtype: "api_retry", max_retries: 10, error: "overloaded"}

    append = fn line -> File.write!(log, JSON.encode!(line) <> "\n", [:append]) end
    mark = stall_mark(ctx, id)

    tick(ctx, 59_000)
    append.(Map.put(retry, :attempt, 2))
    stream_row(ctx, id, &(&1.retrying.attempt == 2 and &1.retry_bytes > bytes))
    assert stall_mark(ctx, id) == mark
    assert notices(ctx) == []

    tick(ctx, 1_000)
    cue(ctx, current(ctx))
    assert [%{to_agent: "main", text: text, mode: "now", wake: 1}] = notices(ctx)
    assert text =~ "Delegate #{name} has stalled: no tool call and no turn end for at least 60 s"
    assert text =~ "its last API request failed and was tried again (overloaded, attempt 2 of 10)"

    # The next try is the same stall, told once.
    append.(Map.put(retry, :attempt, 3))
    stream_row(ctx, id, &(&1.retrying.attempt == 3))
    cue(ctx, current(ctx))
    assert [_] = notices(ctx)

    append.(%{type: "assistant", message: %{content: []}})
    stream_row(ctx, id, &(&1.retrying == nil))
    assert stall_mark(ctx, id) > mark
    tick(ctx, 59_000)
    cue(ctx, current(ctx))
    assert [_] = notices(ctx)
  end

  # F-1069: the parent was told of the request by its prompt, and a person was shown it.
  test "a stall on a held permission request is news", ctx do
    restart(ctx, stall_bound: @subject_stall_bound)
    hold(ctx)
    assert {:ok, %{id: id, brief_uuid: u}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &is_map_key(&1.requests, "req-#{u}"))
    stall_mark(ctx, id)
    tick(ctx, 61_000)
    cue(ctx, current(ctx))
    assert [%{to_agent: "main", text: text, wake: 2}] = notices(ctx)
    assert text =~ "it waits on 1 permission request(s)"
  end

  # F-1077: news waits up to `news_bound:` (15 minutes), far past the stall bound here. A test
  # makes a row wake in Mailbox's table, as its pass does at that bound, and `DeafStream` keeps
  # the row from going in.
  test "news that is not due yet is no stall", ctx do
    {id, name} = bare(ctx)
    {:ok, {:queued, _}} = Mailbox.message(ctx.mailbox, "main", name, "News.", wake: :news)
    assert {:idle, _} = stall_read(ctx, id)
    assert notices(ctx) == []
  end

  @tag :deaf_stream
  test "news past its bound is a row that waits to go in", ctx do
    {id, name} = bare(ctx)
    :ok = __MODULE__.DeafStream.deafen(ctx.mopts[:stream])
    {:ok, {:queued, _}} = Mailbox.message(ctx.mailbox, "main", name, "News.", wake: :news)
    Mailbox.Table.news_due(ctx.mtable, System.system_time(:millisecond), 0)
    assert {:stall, _} = stall_read(ctx, id)
    assert [%{to_agent: "main", text: text}] = notices(ctx)
    assert text =~ "1 row(s) to it wait to go in"
  end

  @tag :deaf_stream
  # The news may ride the waking row, and is then going in too, so no count is asserted.
  test "a waking row beside news is a stall", ctx do
    {id, name} = bare(ctx)
    :ok = __MODULE__.DeafStream.deafen(ctx.mopts[:stream])
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", name, "Word.", wake: :news)
    {:ok, {:queued, _}} = Mailbox.message(ctx.mailbox, "main", name, "News.", wake: :news)
    :ok = Mailbox.Table.update(ctx.mtable, m, wake: 1)
    assert {:stall, _} = stall_read(ctx, id)
    assert [%{to_agent: "main", text: text}] = notices(ctx)
    assert text =~ "row(s) to it wait to go in"
  end

  test "a quiet row is no stall", ctx do
    {id, name} = bare(ctx)
    {:ok, {:queued, _}} = Mailbox.message(ctx.mailbox, "main", name, "Quiet.", wake: false)
    assert {:idle, _} = stall_read(ctx, id)
    assert notices(ctx) == []
  end

  # F-1077: the idle notice says nothing is due, which is false while news waits.
  test "news that waits holds the idle notice", ctx do
    id = idle_past_bound(ctx, wake: :news)
    assert notices(ctx) == []
    assert %{waits: true, told: false} = state_of(current(ctx)).idle[id]
  end

  test "with no news the idle notice is told", ctx do
    idle_past_bound(ctx, nil)
    assert [%{text: text}] = notices(ctx)
    assert text =~ "is idle with no report"
  end

  test "a quiet row does not hold the idle notice", ctx do
    idle_past_bound(ctx, wake: false)
    assert [%{text: text}] = notices(ctx)
    assert text =~ "is idle with no report"
  end

  # Watchdog.tla's Look, Retry and Act (F-893, F-877): the pass reads a due row twice. A retry
  # between the two reads moves the log's offset, and the row is still due.
  test "a retry between the pass's two reads does not put the stall off", ctx do
    standin = start_supervised!({__MODULE__.RetryingStream, ctx.stream})
    restart(ctx, stall_bound: @subject_stall_bound, stream: standin)

    assert {:ok, %{id: id}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "retry")

    %{session: sid} = stream_row(ctx, id, &is_map(&1.retrying))
    log = Path.join(Stream.dir(ctx.dir, sid), "events.jsonl")
    retry = %{type: "system", subtype: "api_retry", max_retries: 10, error: "overloaded"}
    stall_mark(ctx, id)
    tick(ctx, 60_000)
    assert notices(ctx) == []

    append = fn n ->
      File.write!(log, JSON.encode!(Map.put(retry, :attempt, n)) <> "\n", [:append])
    end

    :ok = __MODULE__.RetryingStream.arm(standin, append)
    cue(ctx, current(ctx))
    assert __MODULE__.RetryingStream.tries(standin) >= 2
    assert [%{to_agent: "main", text: text}] = notices(ctx)
    assert text =~ "its last API request failed and was tried again (overloaded, attempt "
  end

  # Delegate.tla's TurnEndsBare, BoundPasses and IdleTold: IdleToldOnce and IdleNoticed.
  test "a delegate idle with no report is told to its parent once per idle state", ctx do
    restart(ctx, idle_bound: @subject_idle_bound)

    assert {:ok, %{id: id, name: name, brief_uuid: u}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "quiet")

    stream_row(ctx, id, &(&1.idle and &1.messages[u].state == :delivered))
    idle_seen(ctx, id)
    assert notices(ctx) == []

    tick(ctx, 60_000)
    cue(ctx, current(ctx))
    assert [%{to_agent: "main", text: text, mode: "now"}] = notices(ctx)
    assert text =~ "Delegate #{name} is idle with no report"

    # Once per idle state: a later cue, and a restart whose bound then passes again, tell no more.
    cue(ctx, current(ctx))
    restart(ctx, idle_bound: @subject_idle_bound)
    idle_seen(ctx, id)
    tick(ctx, 60_000)
    cue(ctx, current(ctx))
    assert [_] = notices(ctx)

    # A turn that starts ends the state: the parent's message, whose turn ends the same way, is
    # a new idle state, told once its bound passes.
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", name, "quiet again")
    {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
    stream_row(ctx, id, &(&1.idle and &1.messages[mu].state == :delivered))
    idle_seen(ctx, id)
    assert [_] = notices(ctx)
    tick(ctx, 60_000)
    cue(ctx, current(ctx))
    assert [_, _] = notices(ctx)

    # Never a kill or a nudge: the delegate took only its brief and the message, and runs on.
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert %{status: "running"} = session_row(ctx, name)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}", "message #{mu}"]
  end

  # Delegate.tla's OwnWakes, OwnTurnEnds and TurnTold (F-155): TurnToldOnce and TurnNotReport.
  # The stand-in's `self` ends the brief's turn and then a turn of its own, as a background
  # command's end wakes it, whose result names no message.
  test "a turn of a delegate's own after its report is told to its parent once", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "self go")

    assert {:ok, %{report: "taken", text: report}} =
             cue_until(ctx, id, &(&1.status == "finished"))

    assert report == "done #{u}"
    key = "key:turn:test:r-self-#{u}"

    {:ok, _} =
      await(fn ->
        cue(ctx, current(ctx))
        if turn_notices(ctx) != [], do: {:ok, :told}
      end)

    # Quiet (F-488): it never wakes the parent, and waits for the parent's next waking row.
    assert [%{to_agent: "main", reply_to: ^key, text: text, wake: 0}] = turn_notices(ctx)
    assert text == "Delegate #{name}, in a turn of its own after its report:\n\non its own"

    # Never the report, and once: a later cue and a restart tell it no more.
    assert [%{kind: "reply", from_agent: ^name, text: ^report}] =
             Enum.filter(rows(ctx), &(&1.reply_to == u))

    cue(ctx, current(ctx))
    cue(ctx, restart(ctx))
    assert [_] = turn_notices(ctx)
  end

  # F-938 (`Owed.tla`): the message's reply comes with its command still open. The command's end
  # begins a turn of its own, whose reply is the word its parent is owed: one waking row, and no
  # quiet one of the same turn, also when `Delegates` restarts between the reply and the word.
  # F-1084: then the parent ends it. With the reply delivered to the parent, the queued word is
  # carried; the operator's forced end leaves it.
  for {restart?, how, status} <- [
        {false, :end, "carried"},
        {true, :end, "carried"},
        {false, {:end, :force}, "queued"}
      ] do
    test "a headless delegate's parent hears once that the work ended, restart: #{restart?}, " <>
           "then #{inspect(how)}",
         ctx do
      fifo = Path.join(ctx.dir, "bg.fifo")
      {_, 0} = System.cmd(program!(:mkfifo), [fifo])

      assert {:ok, %{id: id, name: name}} =
               Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "go")

      assert {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
      {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", name, "bg land it")
      {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
      reply = fn -> Enum.find(rows(ctx), &(&1.reply_to == mu)) end
      {:ok, _} = await(fn -> cue(ctx, current(ctx)) && if(reply.(), do: {:ok, 1}) end)
      cue(ctx, current(ctx))
      assert %{word_due: 1} = Mailbox.Table.get(ctx.mtable, m)
      # F-1033: the word below tells the work's end, so its reply is news.
      assert %{wake: 2} = reply.()
      assert turn_notices(ctx) == []

      if unquote(restart?), do: restart(ctx)
      for line <- ["end\n", "init\n", "end\n"], do: write_pipe!(fifo, line)

      {:ok, [word]} =
        await(fn ->
          cue(ctx, current(ctx))
          with [_ | _] = told <- turn_notices(ctx), do: {:ok, told}, else: (_ -> nil)
        end)

      assert %{id: told, to_agent: "main", from_agent: "framework", wake: 1, text: text} = word

      assert text ==
               "Delegate #{name} has ended the work your message #{m} asked for:\n\n" <>
                 "the command ended"

      # The parent gets the reply by another row, and its report, before it ends the delegate.
      {:ok, {:queued, _}} = Mailbox.message(ctx.mailbox, name, "main", "the command ended")

      for %{from_agent: ^name, id: r} <- rows(ctx),
          do: :ok = Mailbox.Table.update(ctx.mtable, r, status: "delivered")

      {:ok, state} = Delegates.fix_state(current(ctx), "main", name)

      assert {:ok, :stopped} =
               Delegates.fix(current(ctx), "main", name, unquote(Macro.escape(how)), state)

      assert [%{id: ^told, status: unquote(status)}] = turn_notices(ctx)

      cue(ctx, current(ctx))
      cue(ctx, restart(ctx))
      assert [%{id: ^told, text: ^text}] = turn_notices(ctx)
      assert %{word_due: 0} = Mailbox.Table.get(ctx.mtable, m)
    end
  end

  # Remedies.tla's BriefResult, TaskEnds, OwnInit and OwnResult (F-184, F-204): OneReport and
  # NoMessageIntoOwnTurn. The stand-in's `bg` plays the order measured on Claude Code 2.1.322:
  # the brief's result while its background command runs, then, each at the test's word, the
  # command's end, the init of a turn of Claude Code's own, and that turn's result.
  test "a turn a background command's end begins is never a second report or a reply", ctx do
    fifo = Path.join(ctx.dir, "bg.fifo")
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])

    assert {:ok, %{id: id, name: name, brief_uuid: u}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "bg go")

    # F-943: the brief's result is progress while the command runs, so there is no report yet.
    running = stream_row(ctx, id, &(&1.background.tasks == ["t-#{u}"] and &1.idle))
    assert SessionsTurn.stream(running) == :running
    cue(ctx, current(ctx))
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

    # A parent's message waits while the command runs, and through the turn its end begins:
    # read between the end and that turn's init, the delegate is busy (F-196's new-6).
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", name, "Later.")
    write_pipe!(fifo, "end\n")
    ended = stream_row(ctx, id, &(&1.background.changes == 2))
    cue(ctx, current(ctx))
    assert %{status: "queued"} = Mailbox.Table.get(ctx.mtable, m)
    assert {ended.tasks, ended.waking != nil, SessionsTurn.stream(ended)} == {%{}, true, :running}

    # The init: the turn of its own begins, and the message still waits.
    write_pipe!(fifo, "init\n")
    own = stream_row(ctx, id, &(&1.waking == nil and not &1.idle))
    assert {own.unwoken, SessionsTurn.stream(own)} == {0, :running}
    cue(ctx, current(ctx))
    assert %{status: "queued"} = Mailbox.Table.get(ctx.mtable, m)

    # Its result names no message and closes the brief's work: it is the report, told once.
    write_pipe!(fifo, "end\n")
    assert {:ok, %{text: report}} = cue_until(ctx, id, &(&1.report == "taken"))
    assert report == "the command ended"
    {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))

    {:ok, reply} =
      await(fn ->
        cue(ctx, current(ctx))
        with [r] <- Enum.filter(rows(ctx), &(&1.reply_to == mu)), do: {:ok, r}, else: (_ -> nil)
      end)

    assert %{kind: "reply", from_agent: ^name, to_agent: "main", wake: 1} = reply

    assert [%{kind: "reply", text: ^report}] = Enum.filter(rows(ctx), &(&1.reply_to == u))
    assert %{status: "finished", report: "taken", text: ^report} = Table.get(ctx.dtable, id)
    assert turn_notices(ctx) == []
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}", "message #{mu}"]
  end

  # F-943, `Delegate.tla`'s ReportArrives and ClosedWithNothingOpen: the brief's result with a
  # command open is progress. The turn the command's end begins closes the work, and its reply is
  # the one report, which wakes. A person's message waits for that turn and changes nothing.
  test "a headless report waits for its command, and is told once, also after a restart", ctx do
    ctx = with_operator(ctx)
    {%{id: id, name: name, brief_uuid: u}, fifo} = background(ctx)
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "operator", name, "And now?")
    for _ <- 1..3, do: cue(ctx, current(ctx))
    assert %{status: "queued"} = Mailbox.Table.get(ctx.mtable, m)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert woke_main(ctx) == []

    # The command has ended, and the turn its end begins has not: still no report.
    for line <- ["end\n", "init\n"], do: write_pipe!(fifo, line)
    stream_row(ctx, id, &(&1.tasks == %{} and &1.waking == nil and not &1.idle))
    cue(ctx, restart(ctx))
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

    write_pipe!(fifo, "end\n")
    assert {:ok, %{taken_by: "result"}} = cue_until(ctx, id, &(&1.report == "taken"))
    {:ok, _} = mailbox_until(ctx, m, &(&1.status == "delivered"))
    cue(ctx, restart(ctx))
    assert [%{reply_to: ^u, kind: "reply", text: "the command ended"}] = woke_main(ctx)
    assert turn_notices(ctx) == []
  end

  # F-943: with nothing in the background the report is the brief's result, taken by the first
  # settle after `Stream` read it.
  test "a headless report with nothing in the background is taken by the next settle", ctx do
    assert {:ok, %{id: id, brief_uuid: u}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "go")

    fold = stream_row(ctx, id, &(&1.idle and &1.last_result != nil))
    assert Stream.Fold.chain(fold, u) == nil
    cue(ctx, current(ctx))
    assert %{report: "taken", taken_by: "result", text: text} = Table.get(ctx.dtable, id)
    assert text == "done #{u}"
  end

  # F-943, `Delegate.tla`'s OpenBound and BoundHoldsReply: a command that never ends. The notice
  # names it and holds the last reply in full. Should it end after all, that turn is told quietly.
  test "a headless report whose command never ends comes as a notice at the bound", ctx do
    {%{id: id, name: name, brief_uuid: u}, fifo} = background(ctx)
    {:ok, _} = bound_begun(ctx, id)
    tick(ctx, 14_399_000)
    cue(ctx, current(ctx))
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

    tick(ctx, 1_000)

    assert {:ok, %{taken_by: "open_work", text: text}} =
             cue_until(ctx, id, &(&1.report == "taken"))

    assert text =~ "Delegate #{name} has no report: its turn ended with background work"
    assert text =~ "within 14400 s (wait)"
    assert text =~ "Its last reply, which is not a report:\n\ndone #{u}"

    for line <- ["end\n", "init\n", "end\n"], do: write_pipe!(fifo, line)

    {:ok, [notice]} =
      await(fn ->
        cue(ctx, current(ctx))
        with [_ | _] = told <- turn_notices(ctx), do: {:ok, told}, else: (_ -> nil)
      end)

    assert %{wake: 0} = notice
    assert notice.text =~ "the command ended"
    assert [%{text: ^text}] = woke_main(ctx)
  end

  # F-943: its process gone while the report waits. The parent gets the last reply with how it
  # ended, and nothing is resumed. The notice names a command only when one was open.
  for {lines, lead} <- [
        {[], "its process is gone while background work it started was still open (wait)"},
        {["end\n", "init\n"], "its work had ended, and its process went before the turn"}
      ] do
    test "a headless process gone while the report waits, after #{length(lines)} lines", ctx do
      {%{id: id, name: name, brief_uuid: u}, fifo} = background(ctx)
      for line <- unquote(lines), do: write_pipe!(fifo, line)

      if unquote(lines) != [],
        do: stream_row(ctx, id, &(&1.tasks == %{} and &1.waking == nil and not &1.idle))

      kill(session_row(ctx, name).pid)
      stream_row(ctx, id, & &1.gone)

      assert {:ok, %{resumes: 0, taken_by: "open_work", text: text}} =
               cue_until(ctx, id, &(&1.report == "taken"))

      assert text =~ "Delegate #{name} has no report: " <> unquote(lead)
      assert text =~ "Its last reply, which is not a report:\n\ndone #{u}"
    end
  end

  # F-943: its log gone with its process. What it said is in `Stream`'s stored fold.
  test "a headless log lost while the report waits still gives the last reply", ctx do
    {%{id: id, name: name, brief_uuid: u}, _fifo} = background(ctx)
    row = session_row(ctx, name)
    File.rm!(Path.join(Stream.dir(ctx.dir, row.session_id), "events.jsonl"))
    kill(row.pid)
    stream_row(ctx, id, & &1.gone)

    assert {:ok, %{taken_by: "open_work", text: text}} =
             cue_until(ctx, id, &(&1.report == "taken"))

    assert text =~ "its process is gone while background work it started was still open (wait)"
    assert text =~ "Its last reply, which is not a report:\n\ndone #{u}"
  end

  # F-943: `run_delegate` at its own limit reads this.
  test "open_work names the open command and the last reply, and is nil with none open", ctx do
    {%{id: id, name: name, brief_uuid: u}, fifo} = background(ctx)

    assert Delegates.open_work(current(ctx), "main", name) ==
             {:ok, %{open: ["wait"], reply: "done #{u}", gone: false}}

    assert {:refused, {:no_delegate, ^name}} = Delegates.open_work(current(ctx), "other", name)
    for line <- ["end\n", "init\n", "end\n"], do: write_pipe!(fifo, line)
    assert {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    assert Delegates.open_work(current(ctx), "main", name) == {:ok, nil}
  end

  # F-981: before a settle reads the end, the caller is told what the settle will tell the parent.
  for {lines, open} <- [{[], ["wait"]}, {["end\n", "init\n"], []}] do
    test "open_work says the process is gone, with #{inspect(open)} left, until a settle", ctx do
      {%{id: id, name: name, brief_uuid: u}, fifo} = background(ctx)
      for line <- unquote(lines), do: write_pipe!(fifo, line)

      if unquote(lines) != [],
        do: stream_row(ctx, id, &(&1.tasks == %{} and &1.waking == nil and not &1.idle))

      kill(session_row(ctx, name).pid)
      stream_row(ctx, id, & &1.gone)

      assert Delegates.open_work(current(ctx), "main", name) ==
               {:ok, %{open: unquote(open), reply: "done #{u}", gone: true}}

      assert {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
      assert Delegates.open_work(current(ctx), "main", name) == {:ok, nil}
    end
  end

  # F-943: a stop is refused while the command runs, forced or not, as it was before, and the
  # report still comes.
  test "a parent's stop while a headless report waits is refused, and the report comes", ctx do
    {%{id: id, name: name}, fifo} = background(ctx)
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)

    for fix <- [:end, {:end, :force}],
        do: assert({:refused, _} = Delegates.fix(current(ctx), "main", name, fix, state))

    for line <- ["end\n", "init\n", "end\n"], do: write_pipe!(fifo, line)
    assert {:ok, %{text: "the command ended"}} = cue_until(ctx, id, &(&1.report == "taken"))
  end

  # F-943: a row whose progress an earlier build took as the report. Its fold has no chain, so
  # the command's end is told quietly, as before, and there is no second report.
  test "a report taken as the progress before the upgrade gets no second one", ctx do
    {%{id: id, name: name, brief_uuid: u}, fifo} = background(ctx)
    %{session: sid} = stream_row(ctx, id, &(&1.last_result != nil))

    :sys.replace_state(
      ctx.stream,
      fn s ->
        unchained = &Map.new(&1, fn {k, m} -> {k, Map.delete(m, :chain)} end)
        s = update_in(s.delegates[sid].fold.messages, unchained)
        Stream.Table.write(s.db, s.host.name, [{sid, s.delegates[sid]}], nil)
        s
      end,
      scaled(5_000)
    )

    assert {:ok, %{text: progress}} = cue_until(ctx, id, &(&1.report == "taken"))
    assert progress == "done #{u}"
    for line <- ["end\n", "init\n", "end\n"], do: write_pipe!(fifo, line)

    {:ok, [%{wake: 0, text: text}]} =
      await(fn ->
        cue(ctx, current(ctx))
        with [_ | _] = told <- turn_notices(ctx), do: {:ok, told}, else: (_ -> nil)
      end)

    assert text =~ "Delegate #{name}" and text =~ "the command ended"
    assert [%{reply_to: ^u, text: ^progress}] = woke_main(ctx)
  end

  # F-943's finding: a command that runs past the stall bound reads as a stall, as an interactive
  # delegate's does. Only an open run holds the notice back.
  test "a headless delegate whose command runs past the stall bound is told as stalled", ctx do
    restart(ctx, stall_bound: @subject_stall_bound)
    {%{id: id}, _fifo} = background(ctx)
    stall_mark(ctx, id)
    tick(ctx, 60_000)
    cue(ctx, current(ctx))
    assert [%{to_agent: "main", text: text}] = notices(ctx)
    assert text =~ "has stalled"
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
  end

  describe "a message a hook brings into a headless turn (F-950)" do
    # `Owed.tla`'s JoinedToldOnce and WordIsNews: the turn is the delegate's own, and its reply is
    # the message's. So it is no notice, and the word owed for the message is closed with none.
    test "is answered once by a turn of the delegate's own", ctx do
      {name, m, fifo} = own_turn(ctx)
      %{id: two, uuid: uuid} = hook_in(ctx, "main", name, "And the docs?")
      write_pipe!(fifo, "end\n")
      assert %{kind: "reply", text: "the command ended", to_agent: "main"} = answer(ctx, uuid)
      {:ok, _} = mailbox_until(ctx, two, &(&1.word_due == 0))
      cue(ctx, current(ctx))
      cue(ctx, restart(ctx))
      assert [%{reply_to: ^uuid}] = holding(ctx, "the command ended")
      assert %{word_due: 0} = Mailbox.Table.get(ctx.mtable, m)
    end

    # F-437's own end: the turn is told as the message's reply alone, and no notice of it is
    # waited for. The bound runs from the turn's end, and the delegate ends at it.
    test "leaves a delegate that ends by itself at its quiet bound", ctx do
      acts = with_acts(ctx)
      {name, m, fifo} = own_turn(ctx)
      [%{id: id}] = Table.latest_among(ctx.dtable, "test", [name])
      %{id: two, uuid: uuid} = hook_in(ctx, "main", name, "And the docs?")
      write_pipe!(fifo, "end\n")
      %{id: reply} = answer(ctx, uuid)
      mailbox_cued(ctx)
      {:ok, _} = mailbox_until(ctx, two, &(&1.word_due == 0))
      assert %{word_due: 0} = Mailbox.Table.get(ctx.mtable, m)

      # The parent has no transport here: the test delivers what is due to it.
      due = Enum.filter(rows(ctx), &(&1.to_agent == "main" and &1.status == "queued"))
      assert reply in Enum.map(due, & &1.id)
      for row <- due, do: :ok = Mailbox.Table.update(ctx.mtable, row.id, status: "delivered")

      since = quiet_seen(ctx, id)
      tick(ctx, 600_000 - 1)
      cue(ctx, current(ctx))
      assert %{status: "running"} = session_row(ctx, name)
      assert state_of(current(ctx)).quiet[id].since == since
      tick(ctx, 1)
      cue(ctx, current(ctx))
      ended(ctx, name)
      assert [%{act: "end", target: ^name}] = ends(acts)
    end

    # Somebody else's message in that turn: they get its reply, and the parent its word, whose
    # work the turn ended. The turn is not told quietly as well.
    test "of somebody else leaves the parent its one word", ctx do
      ctx = with_operator(ctx)
      {name, m, fifo} = own_turn(ctx)
      %{uuid: uuid} = hook_in(ctx, "operator", name, "And now?")
      write_pipe!(fifo, "end\n")
      assert %{kind: "reply", to_agent: "operator"} = answer(ctx, uuid)
      {:ok, _} = mailbox_until(ctx, m, &(&1.word_due == 0))
      cue(ctx, current(ctx))
      cue(ctx, restart(ctx))

      assert [word] = Enum.filter(holding(ctx, "the command ended"), &(&1.to_agent == "main"))
      assert %{kind: "notice", wake: 1} = word
      assert word.text =~ "has ended the work your message #{m} asked for"
    end

    # The brief's turn: its result is the report and the reply. Both have one text, so when one
    # agent sent the brief and the message, the row stored first goes and the other is `carried`
    # by it. Here that is the reply. The report is taken all the same, the call that waits for it
    # gets it, and the delegate ends.
    test "in the brief's turn is answered first, and the report is taken by that row", ctx do
      hold(ctx)
      assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
      stream_row(ctx, id, &is_map_key(&1.requests, "req-#{u}"))
      %{uuid: uuid} = hook_in(ctx, "main", name, "And the docs?")
      wait = caller(ctx, u, scaled(10_000))
      File.rm!(Path.join(ctx.dir, "hold"))
      allow(ctx, id, u)

      # `Mailbox` alone is cued, so the reply is stored and the report is not.
      stream_row(ctx, id, & &1.idle)
      cued(mailbox(ctx), %{topic: "stream:test", ids: []})
      text = "done #{u}"
      assert %{id: kept, text: ^text} = Enum.find(rows(ctx), &(&1.reply_to == uuid))
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

      assert {:ok, %{status: "finished", taken_by: "result", text: ^text}} =
               cue_until(ctx, id, &(&1.report == "taken"))

      assert %{status: "carried", replaced_by: ^kept, text: ^text} = answer(ctx, u)
      assert_receive {:took, {:ok, %{kind: "reply", text: ^text}}}, scaled(10_000)
      assert {:ok, :delivered} = settle(wait, :written)
      cue(ctx, current(ctx))
      {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
      assert {:ok, :stopped} = Delegates.fix(current(ctx), "main", name, :end, state)
      assert [_] = Enum.reject(holding(ctx, text), &(&1.status == "carried"))
    end

    test "in the brief's turn, of somebody else, gets the reply, and the parent the report",
         ctx do
      ctx = with_operator(ctx)
      hold(ctx)
      assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
      stream_row(ctx, id, &is_map_key(&1.requests, "req-#{u}"))
      %{uuid: uuid} = hook_in(ctx, "operator", name, "And the docs?")
      File.rm!(Path.join(ctx.dir, "hold"))
      allow(ctx, id, u)

      # The reply is stored first here, as above: it never carries the report to somebody else.
      stream_row(ctx, id, & &1.idle)
      cued(mailbox(ctx), %{topic: "stream:test", ids: []})
      assert Enum.any?(rows(ctx), &(&1.reply_to == uuid))
      assert %{report: "none"} = Table.get(ctx.dtable, id)

      assert {:ok, %{text: text}} = cue_until(ctx, id, &(&1.report == "taken"))
      assert text == "done #{u}"
      assert %{text: ^text, to_agent: "operator", replaced_by: nil} = answer(ctx, uuid)
      assert %{text: ^text, to_agent: "main", replaced_by: nil} = answer(ctx, u)
    end

    # `Owed.tla`'s ReportToldOnce: the brief's turn ends with its command open, so its result
    # answers the message and is progress. The report comes after it, and is no word as well.
    test "in a brief's turn with work open is answered, and the report is told once", ctx do
      File.write!(Path.join(ctx.dir, "bg_hold"), "")
      fifo = Path.join(ctx.dir, "bg.fifo")
      {_, 0} = System.cmd(program!(:mkfifo), [fifo])

      assert {:ok, %{id: id, name: name, brief_uuid: u}} =
               Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "bg go")

      stream_row(ctx, id, &(&1.background.tasks != [] and not &1.idle))
      %{id: m, uuid: uuid} = hook_in(ctx, "main", name, "And the docs?")
      write_pipe!(fifo, "turn\n")
      progress = "done #{u}"
      assert %{text: ^progress} = answer(ctx, uuid)
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

      for line <- ["end\n", "init\n", "end\n"], do: write_pipe!(fifo, line)
      assert {:ok, %{taken_by: "result"}} = cue_until(ctx, id, &(&1.report == "taken"))
      {:ok, _} = mailbox_until(ctx, m, &(&1.word_due == 0))
      cue(ctx, restart(ctx))
      assert [%{reply_to: ^u, kind: "reply"}] = holding(ctx, "the command ended")
      assert [%{reply_to: ^uuid}] = holding(ctx, progress)
    end

    # `Owed.tla`'s Heard: the report never stands for the reply. The hook's answer is not known to
    # be written, so the message has no reply as the report comes, and its word stays owed.
    test "with no reply stored yet stays owed when the report comes", ctx do
      File.write!(Path.join(ctx.dir, "bg_hold"), "")
      fifo = Path.join(ctx.dir, "bg.fifo")
      {_, 0} = System.cmd(program!(:mkfifo), [fifo])

      assert {:ok, %{id: id, name: name, brief_uuid: u}} =
               Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "bg go")

      stream_row(ctx, id, &(&1.background.tasks != [] and not &1.idle))
      %{id: m, uuid: uuid} = hook_take(ctx, "main", name, "And the docs?")
      write_pipe!(fifo, "turn\n")
      stream_row(ctx, id, & &1.idle)
      for line <- ["end\n", "init\n", "end\n"], do: write_pipe!(fifo, line)
      assert {:ok, %{taken_by: "result"}} = cue_until(ctx, id, &(&1.report == "taken"))
      for _ <- 1..3, do: cue(ctx, current(ctx))
      assert %{word_due: 1, status: "sending"} = Mailbox.Table.get(ctx.mtable, m)
      assert Mailbox.Table.answer(ctx.mtable, uuid) == nil

      assert {:ok, [^m]} = Mailbox.settle_tool_context(ctx.mailbox, [m], :delivered)
      progress = "done #{u}"
      assert %{kind: "reply", text: ^progress} = answer(ctx, uuid)
      # `Mailbox`'s own cue, as the app passes it on: the delegate's row rests until one comes.
      mailbox_cued(ctx)
      {:ok, _} = mailbox_until(ctx, m, &(&1.word_due == 0))
      assert [%{reply_to: ^u}] = holding(ctx, "the command ended")
    end

    # A finished delegate whose command, begun for the parent's message `m`, has ended and begun a
    # turn of its own, which runs until a line on the FIFO.
    defp own_turn(ctx) do
      fifo = Path.join(ctx.dir, "bg.fifo")
      {_, 0} = System.cmd(program!(:mkfifo), [fifo])

      assert {:ok, %{id: id, name: name}} =
               Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "go")

      assert {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
      {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", name, "bg land it")
      {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
      answer(ctx, mu)
      for line <- ["end\n", "init\n"], do: write_pipe!(fifo, line)
      stream_row(ctx, id, &(&1.tasks == %{} and &1.waking == nil and not &1.idle))
      {name, m, fifo}
    end

    # As `Intake` does it at a tool call's end: the take, and once the answer is written, the settle.
    defp hook_in(ctx, from, name, text) do
      %{id: m} = hook_take(ctx, from, name, text)
      assert {:ok, [^m]} = Mailbox.settle_tool_context(ctx.mailbox, [m], :delivered)
      Mailbox.Table.get(ctx.mtable, m)
    end

    defp hook_take(ctx, from, name, text) do
      {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, from, name, text, mode: :now)
      until = System.os_time(:millisecond) + scaled(5_000)
      sid = session_row(ctx, name).session_id
      assert {:ok, %{ids: [^m]}} = Mailbox.tool_context(ctx.mailbox, name, sid, 10_000, until)
      Mailbox.Table.get(ctx.mtable, m)
    end

    defp answer(ctx, uuid) do
      {:ok, row} =
        await(fn ->
          cue(ctx, current(ctx))
          with %{} = row <- Enum.find(rows(ctx), &(&1.reply_to == uuid)), do: {:ok, row}
        end)

      row
    end

    defp holding(ctx, text), do: Enum.filter(rows(ctx), &(&1.text =~ text))
  end

  # The end of the wait that `w` holds, brought into its running turn by a hook.
  defp ended_by_hook(ctx, w) do
    opts = [key: "wait:test:7", mode: :now]
    {:ok, {:queued, e}} = Mailbox.notify(ctx.mailbox, w.name, "Wait 7 on main landed", opts)
    deadline = System.os_time(:millisecond) + scaled(5_000)
    sid = session_row(ctx, w.name).session_id
    assert {:ok, %{ids: [^e]}} = Mailbox.tool_context(ctx.mailbox, w.name, sid, 10_000, deadline)
    assert {:ok, [^e]} = Mailbox.settle_tool_context(ctx.mailbox, [e], :delivered)
    work(w, %{ends: []})
  end

  # A headless delegate whose brief's turn ended with its command open, and the command's FIFO.
  defp background(ctx) do
    fifo = Path.join(ctx.dir, "bg.fifo")
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])

    assert {:ok, %{id: id} = started} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "bg go")

    stream_row(ctx, id, &(&1.background.tasks != [] and &1.idle))
    {started, fifo}
  end

  defp bound_begun(ctx, id) do
    await(fn -> if cue(ctx, current(ctx)).open_work[id], do: {:ok, 1} end)
  end

  # F-975, `Delegate.tla`'s ReportArrives: the brief's result is held while a run of its is open,
  # a person's turn in between is not the report, and the reply to the run's end is.
  test "a run that ends in a person's turn is told to the parent as the report", ctx do
    ctx = with_operator(ctx)
    w = framework_work(ctx, %{open: ["run-1"]})
    held(ctx, w, ["run run-1"])
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "operator", w.name, "And now?")
    {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))

    # Its end is stored before its part forgets it.
    opts = [key: "run:run-1:ended", kind: :notice, mode: :next_turn]
    {:ok, {:queued, e}} = Mailbox.notify(ctx.mailbox, w.name, "caf-run run-1: ended", opts)
    work(w, %{open: []})
    %{uuid: eu} = Mailbox.Table.get(ctx.mtable, e)
    # The turn may end before its row is marked. The mark's cue then brings the next ask.
    {:ok, _} = mailbox_until(ctx, e, &(&1.status == "delivered"))
    stream_row(ctx, w.id, &(&1.idle and get_in(&1.messages, [eu, :result]) != nil))
    {:ok, row} = mailed_until(ctx, current(ctx), w.id, &(&1.report == "taken"))
    assert %{status: "finished", taken_by: "result", text: text} = row
    assert text == "done #{eu}"

    for _ <- 1..3, do: cue(ctx, current(ctx))
    assert [%{reply_to: u, kind: "reply"}] = Enum.filter(rows(ctx), &(&1.to_agent == "main"))
    assert u == w.brief
    assert Enum.any?(rows(ctx), &(&1.reply_to == mu and &1.to_agent == "operator"))
  end

  # `Delegate.tla`'s RowMarked and MarkUncued: the turn that took the end is over, and its row is
  # not marked delivered yet. The clock stands still, so only the mark's cue brings the report.
  test "an end's row marked after its turn brings the report by that cue", ctx do
    late = start_supervised!({__MODULE__.LateMarkMailbox, {mailbox(ctx), "sending"}})
    w = framework_work(ctx, %{open: ["run-1"]}, mailbox: late)
    held(ctx, w, ["run run-1"])
    opts = [key: "run:run-1:ended", kind: :notice, mode: :next_turn]
    {:ok, {:queued, e}} = Mailbox.notify(ctx.mailbox, w.name, "caf-run run-1: ended", opts)
    work(w, %{open: []})
    %{uuid: eu} = Mailbox.Table.get(ctx.mtable, e)
    stream_row(ctx, w.id, &(&1.idle and get_in(&1.messages, [eu, :result]) != nil))
    held(ctx, w, ["run run-1"])

    :ok = __MODULE__.LateMarkMailbox.mark(late)
    # Any other cue finds nothing new of this delegate.
    for _ <- 1..3, do: cue(ctx, current(ctx))
    {:ok, row} = mailed_until(ctx, current(ctx), w.id, &(&1.report == "taken"))
    assert row.text == "done #{eu}"
  end

  # A row to a delegate at its limit, or with a lost login, stays `queued` for hours. It is in no
  # turn, so no mark of it is due, and a cue of any agent must not bring an ask each time.
  test "an end's row that stays queued brings no ask before the rest is over", ctx do
    queued = start_supervised!({__MODULE__.LateMarkMailbox, {mailbox(ctx), "queued"}})
    w = framework_work(ctx, %{open: ["run-1"]}, mailbox: queued)
    held(ctx, w, ["run run-1"])
    opts = [key: "run:run-1:ended", kind: :notice, mode: :next_turn]
    {:ok, {:queued, e}} = Mailbox.notify(ctx.mailbox, w.name, "caf-run run-1: ended", opts)
    work(w, %{open: []})
    %{uuid: eu} = Mailbox.Table.get(ctx.mtable, e)
    stream_row(ctx, w.id, &(&1.idle and get_in(&1.messages, [eu, :result]) != nil))
    mail_cue(ctx)
    asks = __MODULE__.LateMarkMailbox.asks(queued)

    for _ <- 1..3, do: mail_cue(ctx)
    assert __MODULE__.LateMarkMailbox.asks(queued) == asks

    tick(ctx, 60_000)
    mail_cue(ctx)
    assert __MODULE__.LateMarkMailbox.asks(queued) == asks + 1
    held(ctx, w, ["run run-1"])
  end

  # The operator's forced stop takes no report. The reply that waited goes to the parent all the
  # same, once. `Mailbox` takes no report here, so the stop is seen not to wait for it, and the
  # restart comes between the stop and the notice.
  test "a forced stop hands over the last reply that is held, once, over a restart", ctx do
    standin = start_supervised!({__MODULE__.UnansweredMailbox, {mailbox(ctx), :report, self()}})
    w = framework_work(ctx, %{open: ["run-1"]}, mailbox: standin)
    held(ctx, w, ["run run-1"])

    assert forced_stop(ctx, w.name) == {:ok, {:stopped, :last_reply}}
    assert %{status: "finished", report: "held"} = Table.get(ctx.dtable, w.id)
    assert {:refused, :no_answer} = Mailbox.answer_to(ctx.mailbox, w.brief)

    for _ <- 1..2 do
      restart(ctx)
      {:ok, _} = cue_until(ctx, w.id, &(&1.report == "taken"))
    end

    assert [%{kind: "notice", id: id}] = Enum.filter(rows(ctx), &(&1.reply_to == w.brief))
    assert {:ok, %{id: ^id}} = Mailbox.answer_to(ctx.mailbox, w.brief)
    text = Table.get(ctx.dtable, w.id).text
    assert text =~ "the operator ended it while its report waited for open work (run run-1)"
    assert text =~ "done #{w.brief}"
  end

  test "a forced stop goes on when the last reply can't be read, and says so", ctx do
    standin = start_supervised!({__MODULE__.UnansweredMailbox, {mailbox(ctx), :notices, self()}})
    w = framework_work(ctx, %{open: ["run-1"]}, mailbox: standin)
    stream_row(ctx, w.id, &(&1.idle and get_in(&1.messages, [w.brief, :result]) != nil))

    assert forced_stop(ctx, w.name) == {:ok, {:stopped, :reply_unread}}
    {:ok, row} = cue_until(ctx, w.id, &(&1.report == "taken"))
    assert row.text =~ "its last reply was not read"
  end

  # F-974's stop of a delegate whose log was cut: its fold still has the reply.
  test "a forced stop of a delegate whose log was cut hands over its held reply", ctx do
    w = framework_work(ctx, %{open: ["run-1"]})
    held(ctx, w, ["run run-1"])
    cut_log(ctx, w.id)

    assert forced_stop(ctx, w.name) == {:ok, {:stopped, :log_lines_lost}}
    {:ok, row} = cue_until(ctx, w.id, &(&1.report == "taken"))
    assert row.reason == "log_lines_lost"
    assert row.text =~ "(run run-1)"
    assert row.text =~ "done #{w.brief}"
  end

  # The held result is read from `Stream`'s stored fold, so a restart loses nothing of it.
  test "a held result is the report after a restart, when its run ends with nothing to tell",
       ctx do
    w = framework_work(ctx, %{open: ["run-1"]})
    held(ctx, w, ["run run-1"])
    tick(ctx, 18_000_000)
    held(ctx, w, ["run run-1"])
    restart(ctx, w.opts)
    held(ctx, w, ["run run-1"])
    work(w, %{open: []})
    tick(ctx, 60_000)

    assert {:ok, %{taken_by: "result", text: text}} =
             cue_until(ctx, w.id, &(&1.report == "taken"))

    assert text == "done #{w.brief}"
  end

  # `Delegate.tla`'s RunJoins and StandsAfterTurns: a held wait's end goes into a person's running
  # turn by a hook. It is not taken before that turn ends, and the report holds both replies.
  test "an end that a hook brings into a person's turn waits for that turn's end", ctx do
    ctx = with_operator(ctx)
    w = framework_work(ctx, %{ends: ["wait:7"]})
    held(ctx, w, ["wait 7"])
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "operator", w.name, "ask me first")
    {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
    stream_row(ctx, w.id, &Map.has_key?(&1.requests, "req-" <> mu))

    ended_by_hook(ctx, w)
    tick(ctx, 60_000)
    held(ctx, w, ["wait 7"])

    sid = session_row(ctx, w.name).session_id
    {:ok, _} = Stream.write(ctx.stream, sid, {:answer, "req-" <> mu, :allow})

    assert {:ok, %{taken_by: "result", text: text}} =
             cue_until(ctx, w.id, &(&1.report == "taken"))

    assert text =~ "Its last reply to its brief:\n\ndone #{w.brief}"
    assert text =~ "done #{mu}"
  end

  # F-1070: a held wait's end goes into the turn of the parent's own message. The report quotes that
  # turn's reply, which went to the parent on its own too. One of the two wakes, in either order.
  for first <- [:report, :reply] do
    test "a wait that ends in the turn of the parent's message wakes it once, #{first} first",
         ctx do
      w = framework_work(ctx, %{ends: ["wait:7"]})
      u = w.brief
      held(ctx, w, ["wait 7"])
      {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", w.name, "ask me now")
      {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
      stream_row(ctx, w.id, &Map.has_key?(&1.requests, "req-" <> mu))
      ended_by_hook(ctx, w)
      sid = session_row(ctx, w.name).session_id
      {:ok, _} = Stream.write(ctx.stream, sid, {:answer, "req-" <> mu, :allow})
      answer = fn key -> Enum.find(rows(ctx), &(&1.reply_to == key)) end

      # Only the part that is to be first is told of the turn's end.
      {:ok, _} =
        await(fn ->
          {:ok, _} = Stream.read(ctx.stream)

          if unquote(first) == :report do
            Delegates.cue(current(ctx), %{topic: "stream:test", ids: []})
            state_of(current(ctx))
            if answer.(u), do: {:ok, 1}
          else
            cued(mailbox(ctx), %{topic: "stream:test", ids: []})
            if answer.(mu), do: {:ok, 1}
          end
        end)

      {:ok, _} = await(fn -> cue(ctx, current(ctx)) && if(answer.(u), do: {:ok, 1}) end)
      {:ok, _} = await(fn -> cue(ctx, current(ctx)) && if(answer.(mu), do: {:ok, 1}) end)
      [report, reply] = [answer.(u), answer.(mu)]
      assert report.text =~ "Its last reply to its brief:\n\ndone #{u}"
      assert reply.text == "done #{mu}"

      if unquote(first) == :report do
        assert %{status: "carried", replaced_by: by} = reply
        assert %{id: ^by, wake: 1} = report
        assert report.text =~ reply.text
      else
        assert %{wake: 1, status: "queued"} = reply
        assert %{wake: 2, status: "queued"} = report
      end
    end
  end

  # F-1088: as above, reply first, with a second wait that holds the report past a restart. The turn
  # the report quotes is read from `Stream`'s stored fold, so it is still known.
  test "a late headless report does not wake with a reply its parent has", ctx do
    w = framework_work(ctx, %{ends: ["wait:7"]})
    held(ctx, w, ["wait 7"])
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", w.name, "ask me now")
    {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
    stream_row(ctx, w.id, &Map.has_key?(&1.requests, "req-" <> mu))
    ended_by_hook(ctx, w)
    work(w, %{ends: ["wait:8"]})
    sid = session_row(ctx, w.name).session_id
    {:ok, _} = Stream.write(ctx.stream, sid, {:answer, "req-" <> mu, :allow})
    answer = fn key -> Enum.find(rows(ctx), &(&1.reply_to == key)) end
    {:ok, _} = await(fn -> cue(ctx, current(ctx)) && if(answer.(mu), do: {:ok, 1}) end)
    held(ctx, w, ["wait 8"])
    :ok = Mailbox.Table.update(ctx.mtable, answer.(mu).id, status: "delivered")
    restart(ctx, w.opts)
    work(w, %{ends: []})
    tick(ctx, 60_000)
    {:ok, _} = cue_until(ctx, w.id, &(&1.report == "taken"))
    reply = answer.(mu)
    assert %{wake: 2} = report = answer.(w.brief)
    refute report.text =~ reply.text
    assert report.text =~ "delivery #{reply.uuid}"
  end

  test "a held wait holds a headless report to the bound, which names it", ctx do
    w = framework_work(ctx, %{ends: ["wait:7"]})
    held(ctx, w, ["wait 7"])
    tick(ctx, 14_400_000)
    assert {:ok, row} = cue_until(ctx, w.id, &(&1.report == "taken"))
    assert %{taken_by: "open_work", text: text} = row
    assert text =~ "(wait 7)"
    assert text =~ "done #{w.brief}"
  end

  # The report and the reply to a held wait's end are one text, in whichever order they are stored.
  # The process stands still until `Mailbox` has made its own pass after the write. So the message
  # is seen in its turn only later, and only `Stream`'s cue has it marked then.
  test "a held wait's end tells the parent once too", ctx do
    w = framework_work(ctx, %{ends: ["wait:7"]})
    held(ctx, w, ["wait 7"])
    thaw = frozen(ctx, w.name)
    opts = [key: "wait:test:7", mode: :now]
    {:ok, {:queued, e}} = Mailbox.notify(ctx.mailbox, w.name, "Wait 7 on main landed", opts)
    work(w, %{ends: []})

    {:ok, %{uuid: eu}} =
      await(fn ->
        # The row is read first: a `sending` row's write is in `hands` until that pass begins.
        row = Mailbox.Table.get(ctx.mtable, e)
        s = state_of(ctx.mailbox)
        if row.status == "sending" and s.hands == %{} and s.pass == nil, do: {:ok, row}
      end)

    {:ok, :sent} = thaw.()
    {:ok, _} = mailed_until(ctx, current(ctx), w.id, &(&1.report == "taken"))
    assert heard(ctx, eu) == ["done #{eu}"]
  end

  describe "a tool call that was told its outcome comes later (F-983)" do
    # Such as an agent that says "I asked for it, I wait for the word". `Later.tla`'s
    # OwedOrStored: the message is stored before the call is no longer open.
    test "holds the report, and the reply to its outcome is the one report", ctx do
      w = framework_work(ctx, %{ends: ["call:42"]})
      held(ctx, w, ["call 42"])
      restart(ctx, w.opts)
      held(ctx, w, ["call 42"])
      {e, eu} = outcome(ctx, w)
      {:ok, _} = mailbox_until(ctx, e, &(&1.status == "delivered"))
      stream_row(ctx, w.id, &(&1.idle and get_in(&1.messages, [eu, :result]) != nil))
      {:ok, row} = mailed_until(ctx, current(ctx), w.id, &(&1.report == "taken"))
      assert %{status: "finished", taken_by: "result", text: text} = row
      assert text == "done #{eu}"

      assert heard(ctx, eu) == ["done #{eu}"]
    end

    # The call is no longer open here. Only its message, in no turn yet, holds the report.
    test "holds the report while its stored outcome is in no turn yet", ctx do
      ctx = with_operator(ctx)
      w = framework_work(ctx, %{ends: ["call:42"]})
      held(ctx, w, ["call 42"])
      {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "operator", w.name, "ask me first")
      {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
      stream_row(ctx, w.id, &Map.has_key?(&1.requests, "req-" <> mu))

      {e, eu} = outcome(ctx, w)
      tick(ctx, 60_000)
      held(ctx, w, ["call 42"])

      sid = session_row(ctx, w.name).session_id
      {:ok, _} = Stream.write(ctx.stream, sid, {:answer, "req-" <> mu, :allow})
      {:ok, _} = mailbox_until(ctx, e, &(&1.status == "delivered"))
      {:ok, row} = mailed_until(ctx, current(ctx), w.id, &(&1.report == "taken"))
      assert %{taken_by: "result", text: text} = row
      assert text =~ "done #{eu}"
    end

    # The clock stands still, so nothing but the turn's end brings the report.
    test "holds nothing once its outcome went into the brief's own turn", ctx do
      w = framework_work(ctx, %{ends: ["call:42"]}, brief: "ask me first")
      stream_row(ctx, w.id, &Map.has_key?(&1.requests, "req-" <> w.brief))
      sid = session_row(ctx, w.name).session_id
      {e, _eu} = outcome(ctx, w)
      deadline = System.os_time(:millisecond) + scaled(5_000)

      assert {:ok, %{ids: [^e]}} =
               Mailbox.tool_context(ctx.mailbox, w.name, sid, 10_000, deadline)

      assert {:ok, [^e]} = Mailbox.settle_tool_context(ctx.mailbox, [e], :delivered)
      assert %{status: "running", report: "none"} = Table.get(ctx.dtable, w.id)

      {:ok, _} = Stream.write(ctx.stream, sid, {:answer, "req-" <> w.brief, :allow})
      {:ok, row} = mailed_until(ctx, current(ctx), w.id, &(&1.report == "taken"))
      assert %{taken_by: "result", text: text} = row
      assert text == "done #{w.brief}"
    end

    # Its message could not be stored, so the call stays open: its time counts.
    test "holds the report to the bound at most, which names it", ctx do
      w = framework_work(ctx, %{ends: ["call:42"]})
      held(ctx, w, ["call 42"])
      tick(ctx, 14_400_000)
      assert {:ok, row} = cue_until(ctx, w.id, &(&1.report == "taken"))
      assert %{taken_by: "open_work", text: text} = row
      assert text =~ "(call 42)"
      assert text =~ "done #{w.brief}"
    end

    # As `MCP` does it: the message is stored, and then the call is no longer open.
    defp outcome(ctx, w) do
      text = "Outcome of your records call 42: {\"ok\":\"pushed\"}"
      opts = [key: "mcp-call:42", mode: :now]
      {:ok, {:queued, e}} = Mailbox.notify(ctx.mailbox, w.name, text, opts)
      work(w, %{ends: []})
      {e, Mailbox.Table.get(ctx.mtable, e).uuid}
    end
  end

  # What reaches the parent, once the turn of the message `eu` is answered to it. Of the report and
  # that answer, which have one text, the one stored second is `carried` by the first.
  defp heard(ctx, eu) do
    {:ok, _} =
      await(fn ->
        mail_cue(ctx)
        Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})
        with %{} = row <- Enum.find(rows(ctx), &(&1.reply_to == eu)), do: {:ok, row}
      end)

    for r <- rows(ctx), r.to_agent == "main", r.status != "carried", do: r.text
  end

  # A headless delegate whose brief has its result, with `work` of the framework's.
  defp framework_work(ctx, work, more \\ []) do
    {brief, more} = Keyword.pop(more, :brief, "go")
    work = start_supervised!({Agent, fn -> Map.merge(%{open: [], ends: []}, work) end}, id: :work)
    runs = fn _name, _ms -> {:ok, %{open: Agent.get(work, & &1.open), ended: nil}} end
    ends = fn _name, _ms -> {:ok, Agent.get(work, & &1.ends)} end
    opts = [runs: runs, run_ends: ends] ++ more
    restart(ctx, opts)

    assert {:ok, %{id: id, name: name, brief_uuid: u}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", brief)

    %{id: id, name: name, brief: u, work: work, opts: opts}
  end

  defp work(w, work), do: Agent.update(w.work, &Map.merge(&1, work))

  defp mail_cue(ctx) do
    Delegates.cue(current(ctx), %{topic: "mailbox", ids: []})
    state_of(current(ctx))
  end

  defp forced_stop(ctx, name) do
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    Delegates.fix(current(ctx), "main", name, {:end, :force}, state)
  end

  # As the wiring does it: `Stream` tells `Mailbox` of each row it writes, and by that cue a message
  # is marked in its turn. `Mailbox` tells of its own rows, and `Delegates` gets that cue alone.
  defp mailed_until(ctx, delegates, id, ready?) do
    await(fn ->
      cued(mailbox(ctx), %{topic: "stream:test", ids: []})
      Delegates.cue(delegates, %{topic: "mailbox", ids: []})
      state_of(delegates)
      row = Table.get(ctx.dtable, id)
      if row && ready?.(row), do: {:ok, row}, else: row
    end)
  end

  # The report waits, and `look` names what for.
  defp held(ctx, w, names) do
    {:ok, _} =
      await(fn ->
        cue(ctx, current(ctx))

        case Delegates.open_work(current(ctx), "main", w.name) do
          {:ok, %{open: ^names}} = ok -> ok
          other -> {:not_yet, other}
        end
      end)

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, w.id)
  end

  # The test's `Mailbox` and `Delegates` again, with an operator who may send to any agent.
  defp with_operator(ctx, more \\ []) do
    grants = Grants.new(ctx.mopts[:grants].tree, operator: "operator")
    :ok = stop_supervised(:mailbox)
    mopts = Keyword.put(ctx.mopts, :grants, grants)

    ctx = %{
      ctx
      | mailbox: start_supervised!(Supervisor.child_spec({Mailbox, mopts}, id: :mailbox))
    }

    Process.put(:mailbox, ctx.mailbox)
    restart(ctx, more)
    ctx
  end

  defp woke_main(ctx),
    do: Enum.filter(rows(ctx), &(&1.to_agent == "main" and &1.wake == 1))

  # Delegate.tla's StartAgain: a start idempotent per branch.
  test "a second start of a branch answers its live delegate; one gone with no report starts again",
       ctx do
    hold(ctx)
    assert {:ok, %{id: id, name: name, brief_uuid: u} = first} = start(ctx, "app", "unit/one")

    # Live: the same delegate, with nothing written; the cap of one does not refuse it.
    assert start(ctx, "app", "unit/one") == {:ok, Map.put(first, :already, true)}
    assert [_] = Table.rows(ctx.dtable, "test")
    assert [_] = Enum.filter(rows(ctx), &(&1.kind == "brief"))

    assert {:refused, {:other_parent, ^name}} =
             Delegates.start_delegate(current(ctx), "other", "app", "unit/one", "opus", "Go.")

    # Gone with no report, its agent row settled stopped before Delegates resumes it: a new row,
    # and the old one is never resumed.
    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    kill_delegate(ctx, id, [])

    {:ok, _} =
      await(fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        Sessions.viewer_argv(ctx.sessions, name)
        if session_row(ctx, name).status == "stopped", do: {:ok, 1}
      end)

    File.rm!(Path.join(ctx.dir, "hold"))
    assert {:ok, %{id: two, name: ^name, brief_uuid: u2}} = start(ctx, "app", "unit/one")
    assert two != id
    assert {:ok, %{report: "taken", text: text}} = cue_until(ctx, two, &(&1.status == "finished"))
    assert text == "done #{u2}"

    assert %{status: "finished", report: "unreported", resumes: 0, reason: "replaced"} =
             Table.get(ctx.dtable, id)

    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}", "message #{u2}"]
  end

  test "a start whose init never comes takes a stop, and settles refused", ctx do
    # F-152: a stand-in that never writes its init, held past its first line. The row stays
    # starting; a parent's stop ends its held program by its record, and the start is refused.
    never = Keyword.put(ctx.dopts[:launch], :claude, HeadlessStandIn.write!(ctx.dir, :never))
    delegates = restart(%{ctx | dopts: Keyword.put(ctx.dopts, :launch, never)})
    name = "app-unit-one"

    call =
      Task.async(fn ->
        Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Review it.")
      end)

    {:ok, _} = await(fn -> if match?(%{viewer: "open"}, session_row(ctx, name)), do: {:ok, 1} end)

    # The brief went in right after the hold: the stand-in took it, and wrote no init.
    [%{brief_uuid: u}] = Table.rows(ctx.dtable, "test")
    taken = ["message #{u}"]
    {:ok, _} = await(fn -> if HeadlessStandIn.taken(ctx.dir) == taken, do: {:ok, 1} end)

    {:ok, %{status: "starting", offset: nil} = state} =
      Delegates.fix_state(delegates, "main", name)

    # F-516 (`StopClaim.tla`'s StartingStops): the check the MCP makes before its claim lets
    # the stop through to `stop_starting/3`; it refused report `none` before.
    assert :ok = Delegates.fix_check(:end, state)
    assert :ok = Delegates.fix_check({:end, :force}, state)

    assert {:refused, {:not_started, "starting"}} =
             Delegates.fix(delegates, "main", name, :interrupt, state)

    assert {:ok, :stopped} = Delegates.fix(delegates, "main", name, :end, state)
    assert {:refused, :stopped} = Task.await(call, scaled(5_000))
    assert [%{status: "refused", reason: "stopped"}] = Table.rows(ctx.dtable, "test")
    assert %{status: "refused", reason: "stopped"} = session_row(ctx, name)

    # Its replay settles the brief, whatever the start answered; nothing else went in.
    assert HeadlessStandIn.taken(ctx.dir) == taken

    {:ok, _} =
      await(fn ->
        {:ok, _} = Stream.read(ctx.stream)
        Mailbox.cue(ctx.mailbox, %{topic: "stream:test", ids: []})
        brief = Enum.find(rows(ctx), &(&1.kind == "brief"))
        if brief.status == "delivered", do: {:ok, brief}, else: brief
      end)
  end

  # Move.tla's NoStartWhileDraining: a move's drain starts no delegate under its session.
  describe "a lease (Schedule.tla)" do
    test "a start asks first; a refusal holds nothing, starts nothing and is no failed run",
         ctx do
      %{scheduler: scheduler} = with_scheduler(ctx, allowance: fn _ -> {:spent, 123} end)
      assert {:refused, {:lease, {:allowance, 123}}} = start(ctx, "app", "unit/one")

      assert [%{id: id, status: "refused", reason: reason}] = Table.rows(ctx.dtable, "test")
      assert reason == ~s(["lease",["allowance",123]])
      assert session_row(ctx, "app-unit-one") == nil
      assert Enum.filter(rows(ctx), &(&1.kind == "brief")) == []

      assert [%{outcome: "refused", holder: {"delegate", key}}] = Scheduler.leases(scheduler)
      assert key == "test:#{id}"
    end

    test "queued: its row is live while it waits; the Scheduler's end refuses it", ctx do
      %{scheduler: scheduler, work: work} = with_scheduler(ctx, resources: %{"seat" => 0})
      delegates = current(ctx)

      task =
        Task.async(fn ->
          Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Go.")
        end)

      {:ok, %{id: id}} =
        await(fn -> ok(List.first(Table.with_status(ctx.dtable, "test", ["starting"]))) end)

      assert work_state(work, "test:#{id}") == :live
      # The row is written before the Scheduler is asked. A stop before the request waits there
      # is the other refusal, `:no_scheduler`.
      assert {:ok, _} =
               await(fn ->
                 case Scheduler.waiting(scheduler) do
                   %{"seat" => 1} -> {:ok, :waits}
                   other -> {:not_yet, other}
                 end
               end)

      GenServer.stop(scheduler)
      assert {:refused, {:lease, :scheduler_ended}} = Task.await(task, scaled(5_000))
      assert %{status: "refused"} = Table.get(ctx.dtable, id)
      assert work_state(work, "test:#{id}") == :ended
    end

    test "queued, then refused at its deadline", ctx do
      with_scheduler(ctx, resources: %{"seat" => 0}, max_wait: 50)
      assert {:refused, {:lease, {:deadline, _}}} = start(ctx, "app", "unit/one")
      assert session_row(ctx, "app-unit-one") == nil
    end

    # F-1052: this host held with its own leases starts no delegate, and the answer says why.
    test "under a hold of this host's own leases: queued and refused with its reason", ctx do
      %{scheduler: s} = with_scheduler(ctx, max_wait: @subject_queue_wait)
      assert {:ok, :held} = Scheduler.hold_host(s, "test", "disk full", own: true)
      assert {:refused, {:lease, {{:held, "disk full"}, at}}} = start(ctx, "app", "unit/one")
      assert is_integer(at)

      assert {:ok, %{queued: _, barred: {:held, "disk full"}}} = start_with(ctx, wait: false)
      {:ok, notice} = await(fn -> ok(start_notice(ctx)) end)

      assert notice.text =~
               "this host is held (disk full) and starts no delegate; ask again after"

      assert {:ok, :released} = Scheduler.release_host(s, "test")
      assert {:ok, started} = start_with(ctx, wait: false)
      refute Map.has_key?(started, :queued)
    end

    # Delegate.tla's Queued, StartTold and StartCleared (F-170): the caller is answered at once,
    # and the outcome is the parent's notice, once.
    test "queued with wait: false: its place at once, then its refusal told once", ctx do
      with_scheduler(ctx, resources: %{"seat" => 0}, max_wait: @subject_queue_wait)
      delegates = current(ctx)
      opts = [wait: false]

      assert {:ok, %{id: id, name: "app-unit-one", queued: position, session_id: nil}} =
               Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Go.", opts)

      assert is_integer(position)
      assert %{status: "starting", tell: "main"} = Table.get(ctx.dtable, id)

      {:ok, notice} = await(fn -> ok(start_notice(ctx)) end)
      assert notice.from_agent == "framework" and notice.to_agent == "main"
      assert notice.kind == "notice" and notice.wake == 1
      assert notice.text =~ "app-unit-one, queued for a seat, did not start"
      assert notice.text =~ "refused its lease (deadline); ask again after"
      # StartCleared follows StartTold: the mark is cleared only after Mailbox took the notice,
      # so a read the moment the notice shows can still find it.
      cleared = &match?(%{status: "refused", tell: nil}, Table.get(ctx.dtable, &1))
      {:ok, _} = await(fn -> if cleared.(id), do: {:ok, id} end)

      # A restart between the notice and the mark's clear tells nothing twice: Mailbox has the
      # row's key.
      :ok = Table.update(ctx.dtable, id, tell: "main")
      cue(ctx, delegates)
      {:ok, _} = await(fn -> if Table.get(ctx.dtable, id).tell == nil, do: {:ok, 1} end)
      assert [_one] = Enum.filter(rows(ctx), &(&1.kind == "notice" and &1.to_agent == "main"))
    end

    test "queued with wait: true (the default): the caller waits for the outcome", ctx do
      with_scheduler(ctx, resources: %{"seat" => 0}, max_wait: 50)
      assert {:refused, {:lease, {:deadline, _}}} = start(ctx, "app", "unit/one")
      assert [%{tell: nil}] = Table.rows(ctx.dtable, "test")
      assert start_notice(ctx) == nil
    end

    test "granted: the start runs under a lease that names its row", ctx do
      %{scheduler: scheduler, work: work} = with_scheduler(ctx, [])
      assert {:ok, %{id: id}} = start(ctx, "app", "unit/one")

      key = "test:#{id}"

      assert [
               %{
                 outcome: "granted",
                 class: "delegate",
                 module: "app",
                 account: "work",
                 holder: {"delegate", ^key},
                 released_at: nil
               }
             ] =
               Scheduler.leases(scheduler)

      assert work_state(work, key) == :live
      assert work_state(work, "other:#{id}") == {:unknown, {:not_mine, "other:#{id}"}}
    end

    # Delegate.tla's WorkEndedIsFree (F-163's new-1): a start that reached Sessions after its
    # row was refused at its deadline runs under that row. The row is written refused here
    # while the process runs, as that race leaves it.
    test "a refused start whose process still lives keeps its seat", ctx do
      %{work: work} = with_scheduler(ctx, [])
      hold(ctx)
      assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
      stream_row(ctx, id, &(&1.messages[u].state == :delivered))

      :ok = Table.update(ctx.dtable, id, status: "refused", reason: "interrupted")
      assert %{status: "running"} = session_row(ctx, name)
      assert work_state(work, "test:#{id}") == :live

      # Its process gone and its agent row stopped, the seat goes.
      kill_delegate(ctx, id, [])

      {:ok, _} =
        await(fn ->
          Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
          Sessions.viewer_argv(ctx.sessions, name)
          if session_row(ctx, name).status == "stopped", do: {:ok, 1}
        end)

      assert work_state(work, "test:#{id}") == :ended
    end
  end

  # Delegate.tla's seat (F-301): SeatCloses, SeatFrees, Release, SeatAsked, SeatGranted,
  # SeatTold and Gated, over a real Scheduler and a Mailbox that reads the seat.
  describe "a finished delegate's seat (F-301)" do
    test "2 seats, 2 delegates finish, and a third starts at once without a person", ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 2)
      one = finished(ctx, "unit/one")
      two = finished(ctx, "unit/two")

      # Both leases are released, and the rows stay finished, their processes idle.
      assert [%{released_at: r1}, %{released_at: r2}] = granted(scheduler)
      assert is_integer(r1) and is_integer(r2)
      assert %{status: "running"} = session_row(ctx, Table.get(ctx.dtable, one).name)
      assert %{status: "finished", seat: "free"} = Table.get(ctx.dtable, two)

      # The third is granted at once: not queued, its session started.
      assert {:ok, %{session_id: sid} = third} = begin(ctx, "unit/three")
      assert is_binary(sid) and not Map.has_key?(third, :queued)
      assert [_, _, %{released_at: nil}] = granted(scheduler)
    end

    test "a finished delegate's message with the class full queues, and goes once a seat frees",
         ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 1)
      one = finished(ctx, "unit/one")
      name = Table.get(ctx.dtable, one).name

      # The second takes the seat and holds it: its turn waits on a permission.
      hold(ctx)
      {:ok, %{id: two, brief_uuid: u2}} = begin(ctx, "unit/two")
      stream_row(ctx, two, &(&1.requests["req-" <> u2] != nil))

      # A message to the first: its seat is asked for and queued; the row is not marked.
      {:ok, {:queued, mid}} = Mailbox.message(mailbox(ctx), "main", name, "Again.")
      mailbox_cued(ctx)
      {:ok, _} = cue_until(ctx, one, &(&1.seat == "asking"))
      assert [_] = state_of(scheduler).entries
      cue(ctx, current(ctx))
      assert %{status: "queued"} = Mailbox.Table.get(ctx.mtable, mid)

      # The second finishes and frees its seat: the first is granted it, and the row goes in.
      File.rm!(Path.join(ctx.dir, "hold"))
      allow(ctx, two, u2)
      reported(ctx, two)
      {:ok, _} = freed(ctx, scheduler, two)

      {:ok, %{uuid: m}} = mailbox_until(ctx, mid, &(&1.status == "delivered"))
      assert %{request_id: request} = List.last(granted(scheduler))
      assert String.ends_with?(request, ":1")

      # Its turn answers the message, and once it idles again its seat is freed again.
      {:ok, _} = await(fn -> ok(Enum.find(rows(ctx), &(&1.reply_to == m))) end)
      {:ok, _} = freed(ctx, scheduler, one)
      assert %{seats: 1} = Table.get(ctx.dtable, one)
      assert length(granted(scheduler)) == 3
    end

    # SeatTold of a refusal: the delegate stays finished and its seat free, the row waits, its
    # parent is told once, and only a row stored after that ask asks again.
    test "a finished delegate's ask refused at its deadline leaves its seat free", ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 1, max_wait: @subject_seat_wait)
      one = finished(ctx, "unit/one")
      name = Table.get(ctx.dtable, one).name
      hold(ctx)
      {:ok, %{id: two, brief_uuid: u2}} = begin(ctx, "unit/two")
      stream_row(ctx, two, &(&1.requests["req-" <> u2] != nil))

      {:ok, {:queued, mid}} = Mailbox.message(mailbox(ctx), "main", name, "Again.")
      mailbox_cued(ctx)
      {:ok, _} = cue_until(ctx, one, &(&1.seats == 1 and &1.seat == "free"))
      {:ok, told} = await(fn -> ok(Enum.find(rows(ctx), &(&1.text =~ "was not granted"))) end)
      assert told.to_agent == "main" and told.text =~ "deadline"
      assert %{status: "queued"} = Mailbox.Table.get(ctx.mtable, mid)
      assert %{status: "finished"} = Table.get(ctx.dtable, one)
      assert [%{outcome: "refused", request_id: request}] = refused(scheduler)
      assert String.ends_with?(request, ":1")

      # A later cue asks nothing again; a row stored after the ask does.
      cue(ctx, current(ctx))
      assert %{seats: 1} = Table.get(ctx.dtable, one)
      {:ok, {:queued, _}} = Mailbox.message(mailbox(ctx), "main", name, "Later.")
      mailbox_cued(ctx)
      {:ok, _} = cue_until(ctx, one, &(&1.seats == 2))
    end

    # F-842: the Scheduler's refusal comes as a message, outside a settle, and its notice to
    # the parent is not answered. The row stays asking, not free, and with no cue from here
    # a timer brings the settle that asks again: the parent is told once, and the seat freed.
    test "a seat's refusal whose notice is not answered is told by the timer's settle", ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 1, max_wait: @subject_seat_wait)
      one = finished(ctx, "unit/one")
      name = Table.get(ctx.dtable, one).name
      standin = start_supervised!({__MODULE__.HeldSeatNotice, {mailbox(ctx), self()}})
      restart(ctx, mailbox: standin, scheduler: scheduler)
      hold(ctx)
      {:ok, %{id: two, brief_uuid: u2}} = begin(ctx, "unit/two")
      stream_row(ctx, two, &(&1.requests["req-" <> u2] != nil))

      {:ok, {:queued, mid}} = Mailbox.message(mailbox(ctx), "main", name, "Again.")
      mailbox_cued(ctx)
      # Cued without waiting on Delegates, which the held notice holds for its 5 s.
      {:ok, _} =
        await(
          fn ->
            {:ok, _} = Stream.read(ctx.stream)
            cued(mailbox(ctx), %{topic: "stream:test", ids: []})
            Delegates.cue(current(ctx), %{topic: "stream:test", ids: []})

            receive do
              {:holding, "seat:" <> _ = key} -> {:ok, key}
            after
              100 -> :not_yet
            end
          end,
          scaled(10_000)
        )

      # Not answered within its 5 s: still asking.
      _ = :sys.get_state(current(ctx), scaled(10_000))
      assert %{seats: 1, seat: "asking"} = Table.get(ctx.dtable, one)

      {:ok, row} =
        await(
          fn ->
            case Table.get(ctx.dtable, one) do
              %{seat: "free"} = row -> {:ok, row}
              row -> {:not_yet, row}
            end
          end,
          scaled(15_000)
        )

      assert %{seats: 1, status: "finished"} = row
      assert [told] = Enum.filter(rows(ctx), &(&1.text =~ "was not granted"))
      assert told.to_agent == "main"
      assert %{status: "queued"} = Mailbox.Table.get(ctx.mtable, mid)
    end

    # A full class answers by the Scheduler's queue, never unknown while the Scheduler answers:
    # queued at once for a start that does not wait, the lease for one that waits.
    test "a full class answers queued, and a waiting start gets the seat a finish frees", ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 1)
      hold(ctx)
      {:ok, %{id: one, brief_uuid: u}} = begin(ctx, "unit/one")
      stream_row(ctx, one, &(&1.requests["req-" <> u] != nil))

      assert {:ok, %{queued: 1, session_id: nil}} = begin(ctx, "unit/two", wait: false)
      delegates = current(ctx)

      waits =
        Task.async(fn ->
          Delegates.start_delegate(delegates, "main", "app", "unit/three", "opus", "Go.")
        end)

      {:ok, _} = await(fn -> if length(state_of(scheduler).entries) == 2, do: {:ok, 2} end)

      # The first finishes and frees its seat: the start queued first is granted it.
      File.rm!(Path.join(ctx.dir, "hold"))
      allow(ctx, one, u)
      reported(ctx, one)
      {:ok, _} = freed(ctx, scheduler, one)
      {:ok, two} = until_running(ctx, "app-unit-two", @started)

      # It finishes in turn, and the waiting start is answered its lease.
      reported(ctx, two.id)
      {:ok, _} = freed(ctx, scheduler, two.id)

      assert {:ok, %{name: "app-unit-three", session_id: sid}} =
               Task.await(waits, scaled(@started))

      assert is_binary(sid)
      assert length(granted(scheduler)) == 3
    end

    test "a stop of a finished, idle delegate answers within its bound, and its seat is free",
         ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 1)
      one = finished(ctx, "unit/one")
      name = Table.get(ctx.dtable, one).name

      {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
      assert {:ok, :stopped} = Delegates.fix(current(ctx), "main", name, :end, state)
      {:ok, _} = await(fn -> ok(match?(%{status: "ended"}, session_row(ctx, name)) || nil) end)

      Scheduler.cue(scheduler, %{topic: "delegates:test"})
      assert [%{released_at: at}] = granted(scheduler)
      assert is_integer(at)
      assert {:ok, %{session_id: sid}} = begin(ctx, "unit/two")
      assert is_binary(sid)
    end
  end

  # F-646 (`StartQueue.tla`'s Up, KeepsPlace and OneLive): a start queued for its seat keeps
  # its request on its row, so a restart of Delegates takes it up under the same request id,
  # ahead of a request first asked after it, and a second start of its name answers that row.
  describe "a queued start through a restart of Delegates (F-646)" do
    test "it is taken up in its place, granted once a seat frees, started and told", ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 1)
      hold(ctx)
      {:ok, %{id: one, brief_uuid: u}} = begin(ctx, "unit/one")
      stream_row(ctx, one, &(&1.requests["req-" <> u] != nil))

      assert {:ok, %{id: two, queued: 1}} = begin(ctx, "unit/two", wait: false)
      assert %{status: "starting", start: kept} = Table.get(ctx.dtable, two)

      assert {:ok, %{parent: "main", project: "app", account: "work"}} =
               Table.request(%{start: kept})

      # A request of the same module asked after it, by another requester.
      later = %{id: "later", class: :delegate, module: "app", account: "work"}
      later = Map.merge(later, %{units: %{"seat" => 1}, holder: {"delegate", "test:later"}})
      after_created(ctx, two)
      assert {:queued, %{position: 2}} = Scheduler.request(scheduler, later)

      # Delegates dies, and the Scheduler refuses its queued request `caller_gone` before the
      # new one starts: only the first ask's time keeps the start ahead of `later`.
      Process.exit(current(ctx), :kill)
      {:ok, _} = await(fn -> ok(match?([_], state_of(scheduler).entries) || nil) end)
      delegates = restart(ctx, scheduler: scheduler)
      # Its first settle, and the take-up before it, run once init has answered.
      state_of(delegates)

      [first, second] = entries = Enum.sort_by(state_of(scheduler).entries, & &1.asked_at)
      assert first.pid == delegates and first.req.id =~ "test:#{two}:", queue(entries, delegates)
      assert second.req.id == "later"
      assert %{status: "starting", tell: "main"} = Table.get(ctx.dtable, two)

      # A second start of its name answers that row and writes nothing.
      assert {:ok, %{id: ^two, queued: _, again: true, session_id: nil}} =
               begin(ctx, "unit/two", wait: false)

      assert length(Table.rows(ctx.dtable, "test")) == 2

      # The first finishes and frees its seat: the start taken up is granted it, not `later`.
      File.rm!(Path.join(ctx.dir, "hold"))
      allow(ctx, one, u)
      reported(ctx, one)
      {:ok, _} = freed(ctx, scheduler, one)
      {:ok, row} = until_running(ctx, "app-unit-two", @started)
      assert row.id == two and row.start == nil
      assert [%{req: %{id: "later"}}] = state_of(scheduler).entries

      {:ok, notice} = await(fn -> ok(Enum.find(rows(ctx), &started_notice?(&1, row.name))) end)
      assert notice.to_agent == "main" and notice.wake == 2
    end

    # F-810: the take-up's write meets a busy store. A trigger on the test's own connection
    # aborts it with SQLite's busy text, which `Store` waits out as a held lock. Delegates lives
    # on and asks nothing; the settle waits for the take-up. Once the trigger is gone, the next
    # cue takes the start up in its place, ahead of a request first asked after it.
    test "a take-up that meets a busy store is taken up at the next cue, in its place", ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 1)
      hold(ctx)
      {:ok, %{id: one, brief_uuid: u}} = begin(ctx, "unit/one")
      stream_row(ctx, one, &(&1.requests["req-" <> u] != nil))
      assert {:ok, %{id: two, queued: 1}} = begin(ctx, "unit/two", wait: false)
      later = %{id: "later", class: :delegate, module: "app", account: "work"}
      later = Map.merge(later, %{units: %{"seat" => 1}, holder: {"delegate", "test:later"}})
      after_created(ctx, two)
      assert {:queued, %{position: 2}} = Scheduler.request(scheduler, later)
      Process.exit(current(ctx), :kill)
      {:ok, _} = await(fn -> ok(match?([_], state_of(scheduler).entries) || nil) end)
      %{called_at: called} = Table.get(ctx.dtable, two)

      CodingAgentFramework.Store.query(
        ctx.dtable,
        "CREATE TRIGGER cut BEFORE UPDATE OF called_at ON delegates " <>
          "BEGIN SELECT RAISE(ABORT, 'database is locked'); END",
        []
      )

      delegates = restart(ctx, scheduler: scheduler)
      assert %{take_up: kept} = :sys.get_state(delegates, scaled(10_000))
      assert MapSet.to_list(kept) == [two]
      assert [%{req: %{id: "later"}}] = state_of(scheduler).entries
      assert %{status: "starting", called_at: ^called} = Table.get(ctx.dtable, two)

      CodingAgentFramework.Store.query(ctx.dtable, "DROP TRIGGER cut", [])
      Delegates.cue(delegates, %{topic: "delegates:test"})
      assert %{take_up: nil} = :sys.get_state(delegates, scaled(10_000))
      [first, second] = entries = Enum.sort_by(state_of(scheduler).entries, & &1.asked_at)
      assert first.pid == delegates and first.req.id =~ "test:#{two}:", queue(entries, delegates)
      assert second.req.id == "later"
      assert %{status: "starting", tell: "main"} = Table.get(ctx.dtable, two)
    end

    test "a second start of a name whose call of Sessions is under way answers that row", ctx do
      {standin, first} = start_held(ctx)
      [%{id: id}] = Table.rows(ctx.dtable, "test")

      # The caller retries while the first call still waits for Sessions.
      assert {:ok, %{id: ^id, starting: deadline, again: true}} = start(ctx, "app", "unit/one")
      assert deadline == Table.get(ctx.dtable, id).deadline

      assert {:refused, {:other_parent, "app-unit-one"}} =
               Delegates.start_delegate(current(ctx), "other", "app", "unit/one", "opus", "Go.")

      assert [_one] = Table.rows(ctx.dtable, "test")
      :ok = __MODULE__.HeldStart.release(standin)
      assert {:ok, %{id: ^id}} = Task.await(first, scaled(30_000))
    end
  end

  # F-818 (`StartQueue.tla`'s late Take, SSettle and Settled; NoRefusedRuns): Sessions wrote the
  # agent row and holds the process, and its check's write meets a busy store past the call's
  # deadline. The answer is `deadline`, so the call is not made again: `free/2` refused that
  # second call for the row the first one wrote, while its process ran. The row stays starting
  # until Sessions' settle reads the agent row, also past the row's own deadline, whether
  # Delegates' settle runs before Sessions' or after it.
  describe "a start Sessions answers at its deadline (F-818)" do
    for order <- [:before, :after] do
      test "runs and reports to its parent, Delegates' settle #{order} Sessions'", ctx do
        late_start(ctx, unquote(order))
      end
    end
  end

  # F-757 (`StartQueue.tla`'s Send, Reask and NotLost): a start that met a busy store goes on.
  describe "a start that meets a busy store (F-757)" do
    test "a call of Sessions answered store_busy is made again, and the start runs", ctx do
      # Else the stand-in may have answered, and the row be `finished`, before the read below.
      hold(ctx)
      standin = start_supervised!({__MODULE__.BusyStart, {ctx.sessions, self(), 2}})
      restart(ctx, sessions: standin)

      log =
        CodingAgentFramework.TestLog.capture_log(fn ->
          assert {:ok, %{id: id}} = start(ctx, "app", "unit/one")
          assert %{status: "running"} = Table.get(ctx.dtable, id)
        end)

      assert_received {:start_busy, "app-unit-one"}
      assert_received {:start_busy, "app-unit-one"}
      assert [_one] = Table.rows(ctx.dtable, "test")
      assert log =~ "met a busy store, try 1" and log =~ "met a busy store, try 2"
    end

    test "a queued start's wait lost from memory is asked again by a settle", ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 1)
      hold(ctx)
      {:ok, %{id: one, brief_uuid: u}} = begin(ctx, "unit/one")
      stream_row(ctx, one, &(&1.requests["req-" <> u] != nil))
      {:ok, %{id: two, queued: 1}} = begin(ctx, "unit/two", wait: false)

      # What a busy store left when it put a step back: the row, and no wait of it.
      :sys.replace_state(current(ctx), &%{&1 | pending: %{}}, scaled(5_000))
      Delegates.cue(current(ctx), %{topic: "sessions:test", ids: []})
      %{pending: pending} = state_of(current(ctx))
      assert [%{id: ^two}] = Map.values(pending)
      assert [%{req: %{id: _}}] = state_of(scheduler).entries

      File.rm!(Path.join(ctx.dir, "hold"))
      allow(ctx, one, u)
      reported(ctx, one)
      {:ok, _} = freed(ctx, scheduler, one)

      assert {:ok, %{id: ^two}} = until_running(ctx, "app-unit-two")
    end

    test "a lease answer that meets a busy store is served again, and nothing dies", ctx do
      ctx = with_seats(ctx, 1)
      hold(ctx)
      {:ok, %{id: one, brief_uuid: u}} = begin(ctx, "unit/one")
      stream_row(ctx, one, &(&1.requests["req-" <> u] != nil))
      {:ok, %{id: two, queued: 1}} = begin(ctx, "unit/two", wait: false)
      delegates = current(ctx)
      [request] = Map.keys(state_of(delegates).pending)

      # The refusal's write meets the held store, so its answer has to come round again.
      # The hold tries once, and a part may be writing the file just then.
      assert {:ok, held} =
               await(fn -> Store.hold(Path.join(ctx.dir, "caf.db")) end, scaled(10_000))

      send(delegates, {:lease, request, {:refused, :no_room}})
      assert %{busy: %{skipped: n}, pending: pending} = :sys.get_state(delegates, scaled(30_000))
      assert n >= 1 and is_map_key(pending, request)
      assert %{status: "starting"} = Table.get(ctx.dtable, two)

      :ok = Store.let_go(held)
      assert {:ok, %{reason: why}} = row_when(ctx, two, &(&1.status == "refused"))
      assert why =~ "no_room"
      assert Process.alive?(delegates) and current(ctx) == delegates
    end

    test "a refusal at the deadline keeps what the call last answered", ctx do
      now = Agent.get(ctx.clock, & &1)

      # Not yet due: a settle between the two writes would refuse the row with no reason in it.
      id =
        Table.starting(ctx.dtable, %{
          host: "test",
          branch: "unit/lost",
          name: "app-unit-lost",
          model: "opus",
          brief_uuid: "x",
          deadline: now + 60_000
        })

      Table.update(ctx.dtable, id, reason: "timeout 30000", deadline: now)
      Delegates.cue(ctx.delegates, %{topic: "sessions:test", ids: []})

      assert {:ok, %{reason: "interrupted; its call last answered timeout 30000"}} =
               row_when(ctx, id, &(&1.status == "refused"))
    end
  end

  # F-542 (`Delegate.tla`'s NameTaken, OrphanSettled and OrphanSettles): a running delegate's
  # process is gone, and a later start of its name that Sessions refuses (its worktree
  # detached) writes the name's one agent row anew, refused with no session. Delegates is down
  # meanwhile, so its own resume does not come first. It settles the row failed, its notice the
  # report, and the Scheduler's one seat frees for a new start.
  describe "a running delegate whose agent row a later refused start took (F-542)" do
    test "its row settles failed with the agent row's reason, and its seat frees", ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 1)
      {id, name} = taken(ctx)

      restart(ctx, scheduler: scheduler)
      {:ok, row} = cue_until(ctx, id, &(&1.status == "failed" and &1.report == "taken"))
      assert JSON.decode!(row.reason) == ["agent", "refused", ["worktree", "detached"]]
      assert [%{to_agent: "main", text: text}] = orphan_notices(ctx)
      assert text =~ "#{name} has no process and no session" and text =~ "No report will come"

      # The owner says its work ended, so the Scheduler releases its lease, and a new start
      # under the one seat is granted at once.
      key = {"delegate", "test:#{id}"}

      {:ok, _} =
        await(fn ->
          Scheduler.cue(scheduler, %{topic: "delegates:test"})

          if for(%{holder: ^key, released_at: nil} <- granted(scheduler), do: 1) == [],
            do: {:ok, 1}
        end)

      assert {:ok, %{session_id: sid} = two} = begin(ctx, "unit/two", wait: false)
      assert is_binary(sid) and not Map.has_key?(two, :queued)
    end

    # Delegates runs throughout, and no cue comes after the refused start, so the stop is what
    # meets the row: its resume after the kill did nothing, its account's check unable to tell.
    test "the operator's forced end reaches it, settles it, and answers already stopped", ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 1)
      {id, name} = taken(ctx, scheduler: scheduler, usable: fn _ -> {:unknown, :held} end)
      delegates = current(ctx)

      assert {:ok, %{status: "running", orphan: true} = state} =
               Delegates.fix_state(delegates, "main", name)

      assert :ok = Delegates.fix_check({:end, :force}, state)

      assert {:ok, :already_stopped} =
               Delegates.fix(delegates, "main", name, {:end, :force}, state)

      assert %{status: "failed", report: "taken", reason: reason} = Table.get(ctx.dtable, id)
      assert JSON.decode!(reason) == ["agent", "refused", ["worktree", "detached"]]
      cue(ctx, delegates)
      assert [_] = orphan_notices(ctx)

      # Settled, it answers already stopped, the parent's stop too, and its resume no session.
      assert {:ok, state} = Delegates.fix_state(delegates, "main", name)
      assert {:ok, :already_stopped} = Delegates.fix_check(:end, state)
      assert {:ok, :already_stopped} = Delegates.fix(delegates, "main", name, :end, state)
      assert [_] = orphan_notices(ctx)
    end
  end

  # F-608 (`Delegate.tla`'s StartAgain, RowsRepaired, ReplacedStops and HistorySeatsFree): a
  # start over a running row whose process is gone makes that row history. It stops in the same
  # step, so its owner says its work ended, and the Scheduler releases its seat. A row an
  # earlier build left running is stopped by the first settle after a start, and logged.
  describe "a row a start again made history (F-608)" do
    test "a start again over a row whose process is gone stops it, and its seat frees", ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 2)
      {id, _name} = gone(ctx)

      assert {:ok, %{id: two}} = begin(ctx, "unit/one", wait: false)
      assert two != id
      assert %{status: "finished", report: "unreported"} = Table.get(ctx.dtable, id)
      assert {:ok, _} = released(scheduler, id)
      assert_seat_free(ctx)
    end

    # `Delegate.tla`'s AgentRowEnded and OrphanSettled: Sessions ends the agent row of a row
    # whose process is gone, with no newer row. Delegates is down meanwhile, so its own resume
    # does not come first.
    test "a running row whose agent row ended settles failed, logged, and its seat frees",
         ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 2)
      hold(ctx)
      {:ok, %{id: id, name: name, brief_uuid: u}} = begin(ctx, "unit/one")
      stream_row(ctx, id, &(&1.messages[u].state == :delivered))
      Process.exit(current(ctx), :kill)
      kill_delegate(ctx, id, [])

      {:ok, _} =
        await(fn ->
          Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
          if session_row(ctx, name).status == "stopped", do: {:ok, 1}
        end)

      assert {:ok, :ended} = Sessions.ended(ctx.sessions, name)

      log =
        CodingAgentFramework.TestLog.capture_log(fn ->
          restart(ctx, scheduler: scheduler)
          assert {:ok, _} = cue_until(ctx, id, &(&1.status == "failed"))
        end)

      assert log =~ "row #{id} (#{name}) ran with its agent ended"
      assert ["agent", "ended", _why] = JSON.decode!(Table.get(ctx.dtable, id).reason)
      assert [%{to_agent: "main"}] = Enum.filter(rows(ctx), &(&1.text =~ "agent row was ended"))
      assert {:ok, _} = released(scheduler, id)
      assert_seat_free(ctx)
    end

    test "a row an earlier build left running is stopped at a start, logged, its seat freed",
         ctx do
      %{scheduler: scheduler} = ctx = with_seats(ctx, 2)
      hold(ctx)
      {:ok, %{id: id, name: name, brief_uuid: u}} = begin(ctx, "unit/one")
      stream_row(ctx, id, &(&1.messages[u].state == :delivered))
      Process.exit(current(ctx), :kill)
      kill_delegate(ctx, id, [])

      # A newer start of its name, written as an earlier build wrote it: the old row left
      # running, which its owner answers live, so the Scheduler keeps its lease.
      start = %{host: "test", name: name, branch: "unit/one", model: "opus", deadline: 0}
      Table.starting(ctx.dtable, Map.put(start, :brief_uuid, Stream.uuid()))
      Scheduler.cue(scheduler, %{topic: "delegates:test"})
      key = {"delegate", "test:#{id}"}
      assert [%{released_at: nil}] = for(%{holder: ^key} = l <- granted(scheduler), do: l)

      log =
        CodingAgentFramework.TestLog.capture_log(fn ->
          restart(ctx, scheduler: scheduler)
          state_of(current(ctx))
        end)

      assert log =~ "row #{id} (#{name}) was left running behind a newer start of its name"

      assert %{status: "finished", report: "unreported", reason: "replaced"} =
               Table.get(ctx.dtable, id)

      assert {:ok, _} = released(scheduler, id)
    end
  end

  # A running delegate of `main` whose process was killed, its agent row settled stopped
  # before Delegates resumes it. Answers its row's id and its name.
  defp gone(ctx) do
    hold(ctx)
    {:ok, %{id: id, name: name, brief_uuid: u}} = begin(ctx, "unit/one")
    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    kill_delegate(ctx, id, [])

    {:ok, _} =
      await(fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        Sessions.viewer_argv(ctx.sessions, name)
        if session_row(ctx, name).status == "stopped", do: {:ok, 1}
      end)

    File.rm!(Path.join(ctx.dir, "hold"))
    {id, name}
  end

  # Cues the Scheduler, as the app's wiring would at the row's write, until no lease of row
  # `id` is held.
  defp released(scheduler, id) do
    key = {"delegate", "test:#{id}"}

    await(fn ->
      Scheduler.cue(scheduler, %{topic: "delegates:test"})
      if for(%{holder: ^key, released_at: nil} <- granted(scheduler), do: 1) == [], do: {:ok, id}
    end)
  end

  # Of two seats, the new row holds one; a start of another branch takes the other at once.
  defp assert_seat_free(ctx) do
    assert {:ok, %{session_id: sid} = three} = begin(ctx, "unit/two", wait: false)
    assert is_binary(sid) and not Map.has_key?(three, :queued)
  end

  test "a running row whose agent row another start took takes only a stop" do
    state = %{status: "running", report: "none", resumes: 0, gone: true, ended: true}
    state = Map.merge(state, %{interactive: false, limited: false, orphan: true})
    assert Delegates.fix_check(:end, state) == :ok
    assert Delegates.fix_check({:end, :force}, state) == :ok
    assert Delegates.fix_check(:resume, state) == {:refused, :no_session}
    assert Delegates.fix_check(:interrupt, state) == {:refused, :no_session}
  end

  # A running delegate of `main`, its process killed, then a start of its name that Sessions
  # refused, its worktree detached. Delegates is down meanwhile; with `more`, it runs again
  # with those options from before the kill. Answers its row's id and its name.
  defp taken(ctx, more \\ nil) do
    hold(ctx)
    {:ok, %{id: id, name: name, brief_uuid: u}} = begin(ctx, "unit/one")
    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    {:ok, launch} = Delegates.launch(current(ctx), name)
    if more, do: restart(ctx, more), else: Process.exit(current(ctx), :kill)
    kill_delegate(ctx, id, [])
    if more, do: state_of(current(ctx))

    {:ok, %{cwd: cwd}} =
      await(fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        Sessions.viewer_argv(ctx.sessions, name)
        ok(Enum.find([session_row(ctx, name)], &(&1.status == "stopped")))
      end)

    git!(ctx, ["-C", cwd, "checkout", "-q", "--detach"])
    {:ok, account} = Accounts.ready(Keyword.fetch!(ctx.dopts, :accounts), "work")
    launch = launch ++ [parent: "main", options: %{}]

    assert {:refused, {:worktree, :detached}} =
             Sessions.start(ctx.sessions, name, account, launch)

    assert %{status: "refused"} = session_row(ctx, name)
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    {id, name}
  end

  defp orphan_notices(ctx),
    do: Enum.filter(rows(ctx), &(&1.kind == "notice" and &1.text =~ "no process and no session"))

  # F-301's new-3: a fix's call waits behind a settle, which read Stream's rows once for each
  # finished delegate's own turns. Three finished delegates: one read of the rows per settle.
  test "a settle reads Stream's rows once for every finished delegate's own turns", ctx do
    projects = Map.update!(ctx.dopts[:projects], "app", &%{&1 | cap: 3})
    ctx = %{ctx | dopts: Keyword.put(ctx.dopts, :projects, projects)}
    restart(ctx)

    for b <- ~w(unit/a unit/b unit/c) do
      {:ok, %{id: id}} = begin(ctx, b)
      reported(ctx, id)
    end

    delegates = current(ctx)
    :erlang.trace(ctx.stream, true, [:receive, {:tracer, self()}])
    Delegates.cue(delegates, %{topic: "stream:test", ids: []})
    state_of(delegates)
    :erlang.trace(ctx.stream, false, [:receive])
    ref = :erlang.trace_delivered(ctx.stream)
    assert_receive {:trace_delivered, _, ^ref}
    assert calls_from(delegates, []) == [:rows]
  end

  # The calls the traced process took from `pid`, in order.
  defp calls_from(pid, acc) do
    receive do
      {:trace, _, :receive, {:"$gen_call", {^pid, _}, req}} -> calls_from(pid, [req | acc])
      {:trace, _, :receive, _} -> calls_from(pid, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The Scheduler's queue as an order check read it: for each entry, whether this Delegates
  # asked it, its request id, its first ask's time and its place in arrival. A failed check
  # names it, so a run on another host shows which half of the order broke.
  defp queue(entries, delegates),
    do: inspect(for(e <- entries, do: {e.pid == delegates, e.req.id, e.asked_at, e.seq}))

  # F-1081: news waits for `news_bound:`, so a free seat is not asked for until then. The bound
  # is long enough for the checks before it.
  @subject_news_bound 4_000

  test "news alone asks for a seat only at its bound, and then goes in", ctx do
    {ctx, id, name} = seat_free(ctx, news_bound: scaled(@subject_news_bound))
    mid = said(ctx, name, "News.", wake: :news)
    assert {"free", nil} = seat_of(ctx, id)
    # Mailbox's own cue at the bound: no row is stored then, so nothing else tells of it.
    wired(ctx, mid)
    goes_in(ctx, id, mid)
  end

  test "a waking row asks for the seat at once and takes the news along", ctx do
    {ctx, id, name} = seat_free(ctx, [])
    news = said(ctx, name, "News.", wake: :news)
    assert {"free", nil} = seat_of(ctx, id)
    waking = said(ctx, name, "Go on.", [])
    assert {_, ^waking} = seat_of(ctx, id)
    goes_in(ctx, id, waking)
    assert Mailbox.Table.get(ctx.mtable, news).status != "queued"
  end

  test "news still asks for its seat after a restart of Delegates", ctx do
    {ctx, id, name} = seat_free(ctx, news_bound: scaled(@subject_news_bound))
    mid = said(ctx, name, "News.", wake: :news)
    restart(ctx, scheduler: ctx.scheduler)
    cue(ctx, current(ctx))
    assert {"free", nil} = seat_of(ctx, id)
    wired(ctx, mid)
    goes_in(ctx, id, mid)
  end

  # Mailbox takes no name, so its restart takes Delegates along, as a supervisor would.
  test "news still asks for its seat after a restart of Mailbox", ctx do
    {ctx, id, name} = seat_free(ctx, news_bound: scaled(@subject_news_bound))
    mid = said(ctx, name, "News.", wake: :news)
    GenServer.stop(mailbox(ctx))
    Process.put(:mailbox, start_mailbox(ctx))
    restart(ctx, scheduler: ctx.scheduler)
    cue(ctx, current(ctx))
    assert {"free", nil} = seat_of(ctx, id)
    wired(ctx, mid)
    goes_in(ctx, id, mid)
  end

  # A finished delegate with its seat free, under a Mailbox whose cues come to this test.
  defp seat_free(ctx, more) do
    test = self()
    mopts = [{:notify, &send(test, {:mail, &1})} | more] ++ ctx.mopts
    ctx = with_seats(%{ctx | mopts: mopts}, 1)
    ctx = %{ctx | mopts: [{:delegate, &Work.delegate(ctx.work, &1)} | ctx.mopts]}
    id = finished(ctx, "unit/seat")
    {ctx, id, Table.get(ctx.dtable, id).name}
  end

  # A message from the parent, with `Mailbox`'s cue of its store handed to `Delegates`.
  defp said(ctx, name, text, opts) do
    {:ok, {:queued, id}} = Mailbox.message(mailbox(ctx), "main", name, text, opts)
    wired(ctx, id)
    id
  end

  # Hands `Delegates` the next cue `Mailbox` writes of row `id`, and waits for its pass.
  defp wired(ctx, id) do
    assert_receive {:mail, %{ids: [^id]} = cue}, scaled(20_000)
    Delegates.cue(current(ctx), cue)
    state_of(current(ctx))
  end

  defp seat_of(ctx, id) do
    row = Table.get(ctx.dtable, id)
    {row.seat, row.asked_for}
  end

  # Mailbox puts no row into a delegate with its seat free, so a row gone in had its grant.
  defp goes_in(ctx, id, mid) do
    {:ok, _} = cue_until(ctx, id, &(&1.asked_for != nil))
    {:ok, _} = mailbox_until(ctx, mid, &(&1.status != "queued"))
  end

  # A Mailbox that reads the seat and a Scheduler of `n` seats, with a parent's cap of 3.
  defp with_seats(ctx, n, more \\ []) do
    {:ok, work} = Work.open(ctx.dopts[:db], ctx.dopts[:db], "test")
    :ok = stop_supervised(:mailbox)
    mopts = [{:delegate, &Work.delegate(work, &1)} | ctx.mopts]
    Process.put(:mailbox, start_supervised!(Supervisor.child_spec({Mailbox, mopts}, id: :seats)))
    projects = Map.update!(ctx.dopts[:projects], "app", &%{&1 | cap: 3})
    ctx = %{ctx | dopts: Keyword.put(ctx.dopts, :projects, projects)}
    Map.merge(ctx, with_scheduler(ctx, [resources: %{"seat" => n}] ++ more))
  end

  # A delegate of `branch` started, finished, its report delivered by a waiting call, and its
  # seat freed and released. Answers its row's id.
  defp finished(ctx, branch) do
    {:ok, %{id: id}} = begin(ctx, branch)
    reported(ctx, id)
    {:ok, _} = freed(ctx, ctx.scheduler, id)
    id
  end

  # Its report taken once its turn ended, then delivered to a call that waits on it.
  defp reported(ctx, id) do
    {:ok, %{brief_uuid: u}} = cue_until(ctx, id, &(&1.report == "taken"))
    wait = caller(ctx, u, 10_000)
    assert_receive {:took, {:ok, _}}, scaled(10_000)
    assert {:ok, :delivered} = settle(wait, :written)
    mailbox_cued(ctx)
  end

  # The cue a write of `Mailbox` (a message stored, a delivery) brings `Delegates` in the app: the
  # finished row that asked it is walked again (F-877).
  defp mailbox_cued(ctx), do: Delegates.cue(current(ctx), %{topic: "mailbox", ids: []})

  # Cues until row `id`'s seat is free, then cues the Scheduler, as the app's wiring would at
  # that row's write, until it released every lease of the row. `Mailbox`'s cue goes too: a
  # settle reads it once, before its rows' steps (F-927), so the answer a step stores there
  # frees the seat at the settle which that write's cue brings.
  defp freed(ctx, scheduler, id) do
    {:ok, _} =
      await(fn ->
        mailbox_cued(ctx)
        cue(ctx, current(ctx))
        row = Table.get(ctx.dtable, id)
        if row && row.seat == "free", do: {:ok, row}, else: row
      end)

    key = {"delegate", "test:#{id}"}

    await(fn ->
      Scheduler.cue(scheduler, %{topic: "delegates:test"})
      held = for %{holder: ^key, released_at: nil} = l <- granted(scheduler), do: l
      if held == [], do: {:ok, id}
    end)
  end

  defp granted(scheduler),
    do: for(%{outcome: "granted"} = l <- Scheduler.leases(scheduler), do: l)

  defp refused(scheduler),
    do: for(%{outcome: "refused"} = l <- Scheduler.leases(scheduler), do: l)

  defp begin(ctx, branch, opts \\ []),
    do: Delegates.start_delegate(current(ctx), "main", "app", branch, "opus", "Go.", opts)

  # The row of `name`'s start once it runs (`finished` is reached only through `running`). Any
  # other end fails at once with the row, as a wait for `running` alone read each as nil (F-838).
  # Run out, it names the row, Delegates' waits in memory and the Scheduler's entries and leases.
  defp until_running(ctx, name, bound \\ scaled(5_000)) do
    newest = fn -> Enum.find(Table.latest(ctx.dtable, "test"), &(&1.name == name)) end

    check = fn ->
      case newest.() do
        %{status: status} = row when status in ~w(running finished) -> {:ok, {:ran, row}}
        %{status: status} = row when status in ~w(waiting starting) -> {:not_yet, row}
        nil -> {:not_yet, nil}
        row -> {:ok, {:ended, row}}
      end
    end

    case await_or_timeout(check, bound) do
      {:ok, {:ran, row}} ->
        {:ok, row}

      {:ok, {:ended, row}} ->
        flunk("#{name}'s start ended #{row.status}, not running: #{inspect(row)}")

      {:timeout, _} ->
        flunk(
          "#{name}'s start not running within #{bound} ms; its row: #{inspect(newest.())}; " <>
            "Delegates' waits: #{inspect(waits_in_memory(ctx))}; " <>
            "the Scheduler's: #{inspect(scheduled(ctx[:scheduler]))}"
        )
    end
  end

  defp waits_in_memory(ctx) do
    pending = :sys.get_state(current(ctx), scaled(5_000)).pending
    Map.new(pending, fn {key, wait} -> {key, Map.take(wait, [:id, :name, :from, :seat])} end)
  catch
    :exit, why -> {:no_state, why}
  end

  defp scheduled(nil), do: nil

  defp scheduled(scheduler) do
    entries = for e <- :sys.get_state(scheduler, scaled(5_000)).entries, do: {e.req.id, e.pid}

    leases =
      for l <- Scheduler.leases(scheduler), do: Map.take(l, [:holder, :outcome, :released_at])

    %{entries: entries, leases: leases}
  catch
    :exit, why -> {:no_state, why}
  end

  # A Scheduler over a seat, and a Delegates that asks it, in place of the setup's.
  # Until the wall clock passed the millisecond row `id` was created in. A start asked again
  # keeps that time as its place (`first:`), and the Scheduler reads the wall clock here, so a
  # request asked in the same millisecond would tie with it and go first by its `seq` (F-838).
  defp after_created(ctx, id) do
    %{created_at: at} = Table.get(ctx.dtable, id)
    {:ok, _} = await(fn -> if System.os_time(:millisecond) > at, do: {:ok, at} end)
  end

  defp with_scheduler(ctx, more) do
    {:ok, work} = Work.open(ctx.dopts[:db], ctx.dopts[:db], "test")

    sopts =
      Keyword.merge(
        [
          db: Path.join(ctx.dir, "leases.db"),
          host: "test",
          resources: %{"seat" => 1},
          holders: %{"delegate" => &Work.states(work, &1)}
        ],
        more
      )

    spec = Supervisor.child_spec({Scheduler, sopts}, id: make_ref(), restart: :temporary)
    scheduler = start_supervised!(spec)
    Process.exit(current(ctx), :kill)
    opts = ctx.dopts |> Keyword.put(:mailbox, mailbox(ctx)) |> Keyword.put(:scheduler, scheduler)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    Process.put(:delegates, start_supervised!(child))
    %{scheduler: scheduler, work: work}
  end

  # Limit.tla's StartRefusedAtLimit, AnswerWait, a restart that keeps the row, Pick again at a
  # newer limit, and StartAtReset (F-196): the start waits as its row, told to its parent after.
  test "a start refused at a usage limit waits as its row, and starts at its reset", ctx do
    until = limit(ctx, 3_600)

    assert {:ok, %{id: id, name: "app-unit-one", waiting: ^until, session_id: nil}} =
             start(ctx, "app", "unit/one")

    assert %{status: "waiting", tell: "main", until: ^until, waited: nil} = row = get(ctx, id)
    assert row.deadline == until + 120_000
    assert session_row(ctx, "app-unit-one") == nil
    assert {:refused, {:waiting, "app-unit-one"}} = start(ctx, "app", "unit/one")

    assert {:refused, {:cap, 1, [%{name: "app-unit-one", why: :waiting}]}} =
             start(ctx, "app", "unit/two")

    # The prompt's answer `wait` once per reset; a restart keeps the row.
    assert {:ok, :waiting} = Delegates.answer_wait(current(ctx), id, "wait", "sam")
    assert {:refused, :settled} = Delegates.answer_wait(current(ctx), id, "leave", "sam")
    restart(ctx)
    assert %{status: "waiting", waited: "sam"} = get(ctx, id)

    # At its deadline a newer limit holds the account: the row waits for that reset, its
    # prompt open again.
    later = limit(ctx, 7_200)
    Agent.update(ctx.clock, fn _ -> until + 120_000 end)
    cue(ctx, current(ctx))
    assert %{status: "waiting", until: ^later, waited: nil} = get(ctx, id)

    # Past that reset the pick finds room: the start goes on under its own row, and its parent
    # is told once.
    Agent.update(ctx.clock, fn _ -> later + 120_000 end)
    assert {:ok, %{report: "taken"}} = cue_until(ctx, id, &(&1.status == "finished"))
    assert %{account: "work", parent: "main"} = session_row(ctx, "app-unit-one")
    {:ok, notice} = await(fn -> ok(waited_notice(ctx)) end)
    assert notice.to_agent == "main" and notice.text =~ "app-unit-one, which waited for"
    assert notice.text =~ "has started"
  end

  test "each time a start begins to wait for a limit is recorded once", ctx do
    ctx = %{ctx | dopts: Keyword.put(ctx.dopts, :acts, acts(ctx).pid)}
    restart(ctx)
    until = limit(ctx, 3_600)
    assert {:ok, %{id: id, waiting: ^until}} = start(ctx, "app", "unit/one")
    later = limit(ctx, 7_200)
    Agent.update(ctx.clock, fn _ -> until + 120_000 end)
    cue(ctx, current(ctx))
    assert %{status: "waiting", until: ^later} = get(ctx, id)
    cue(ctx, current(ctx))

    assert {:ok, %{rows: [first, second]}} =
             CodingAgentFramework.Acts.Waits.read(Path.join(ctx.dir, "acts.db"), [])

    assert %{delegate: "app-unit-one", project: "app", model: "opus", until: ^until} = first
    assert %{until: ^later} = second
  end

  # F-1054: the app replaced the model while the start waited. The stored start goes on, on the new
  # id, which both rows then keep; a start that names the old one now is refused.
  test "a waiting start on a model replaced since starts on the new one", ctx do
    until = limit(ctx, 3_600)
    assert {:ok, %{id: id, waiting: ^until}} = start(ctx, "app", "unit/one")
    replaced = %{"opus" => "claude-opus-5-6"}
    :sys.replace_state(ctx.sessions, &%{&1 | replaced_models: replaced}, scaled(5_000))
    restart(ctx, replaced_models: replaced)

    assert start(ctx, "app", "unit/two") ==
             {:refused, {:model_replaced, "opus", "claude-opus-5-6"}}

    Agent.update(ctx.clock, fn _ -> until + 120_000 end)
    assert {:ok, %{model: model}} = cue_until(ctx, id, &(&1.status == "finished"))
    assert model == "claude-opus-5-6"
    assert %{model: ^model} = session_row(ctx, "app-unit-one")
  end

  # F-1079: the agent's row decides what a resume launches on. `switch/3` writes it as
  # `Mailbox.set_model/4` and `set_effort/4` do, once the running session confirmed.
  test "a resume keeps the model the delegate was switched to", ctx do
    {id, name} = held_at_low(ctx)
    switch(ctx, name, {:model, "sonnet"})
    assert {:ok, launch} = Delegates.launch(current(ctx), name)
    assert {launch[:model], launch[:effort]} == {"sonnet", "low"}
    kill_delegate(ctx, id, [])
    {:ok, _} = resumed(ctx, id)
    assert %{model: "sonnet", effort: "low"} = session_row(ctx, name)
  end

  test "a resume keeps the effort the delegate was switched to", ctx do
    {id, name} = held_at_low(ctx)
    switch(ctx, name, {:effort, "high"})
    assert {:ok, launch} = Delegates.launch(current(ctx), name)
    assert {launch[:model], launch[:effort]} == {"opus", "high"}
    kill_delegate(ctx, id, [])
    {:ok, _} = resumed(ctx, id)
    assert %{model: "opus", effort: "high"} = session_row(ctx, name)
  end

  test "a resume of a delegate nobody switched keeps the start's model and effort", ctx do
    {id, name} = held_at_low(ctx)
    kill_delegate(ctx, id, [])
    {:ok, _} = resumed(ctx, id)
    assert %{model: "opus", effort: "low"} = session_row(ctx, name)
  end

  # A lost delegate is resumed once, so the later switch is read from the next resume's launch,
  # which a move takes.
  test "a later switch decides the resume after an earlier one", ctx do
    {id, name} = held_at_low(ctx)
    switch(ctx, name, {:model, "sonnet"})
    kill_delegate(ctx, id, [])
    # The resumed process holds its turn again, so it can be switched while it runs.
    {:ok, _} = resumed(ctx, id)
    assert %{model: "sonnet"} = session_row(ctx, name)
    switch(ctx, name, {:model, "haiku"})
    switch(ctx, name, {:effort, "high"})
    assert {:ok, launch} = Delegates.launch(current(ctx), name)
    assert {launch[:model], launch[:effort]} == {"haiku", "high"}
  end

  # F-1054 holds for the agent row's name too.
  test "a resume on a switched model replaced since runs on the new one", ctx do
    {id, name} = held_at_low(ctx)
    switch(ctx, name, {:model, "sonnet"})
    replaced = %{"sonnet" => "claude-sonnet-5-6"}
    :sys.replace_state(ctx.sessions, &%{&1 | replaced_models: replaced}, scaled(5_000))
    restart(ctx, replaced_models: replaced)
    kill_delegate(ctx, id, [])
    {:ok, _} = resumed(ctx, id)
    assert %{model: "claude-sonnet-5-6"} = session_row(ctx, name)
  end

  # A held start has no agent row yet, so its own row decides.
  test "a start held at a usage limit starts with the model and effort it named", ctx do
    until = limit(ctx, 3_600)
    assert {:ok, %{id: id, waiting: ^until}} = start_with(ctx, effort: "low")
    assert session_row(ctx, "app-unit-one") == nil
    Agent.update(ctx.clock, fn _ -> until + 120_000 end)
    assert {:ok, _} = cue_until(ctx, id, &(&1.status == "finished"))
    assert %{model: "opus", effort: "low"} = session_row(ctx, "app-unit-one")
  end

  # F-932 (`Limit.tla`'s PickUnsure and StartBound): at its deadline a waiting start whose account
  # checks cannot tell asks again at each later pass. Usage not yet read, after a restart, takes
  # the same bound, which the row keeps. Past the row's deadline plus `check_wait:` (5 minutes by
  # default) the row is refused, its accounts unchecked, and nothing starts.
  test "a waiting start whose checks cannot tell asks again until its bound", ctx do
    until = limit(ctx, 3_600)
    assert {:ok, %{id: id, waiting: ^until}} = start(ctx, "app", "unit/one")
    bound = until + 120_000 + 300_000

    restart(ctx, usable: fn _ -> {:unknown, :store_busy} end)
    Agent.update(ctx.clock, fn _ -> until + 120_000 end)
    cue(ctx, current(ctx))
    assert %{status: "waiting"} = get(ctx, id)

    db = Path.join(ctx.dir, "unread.db")
    usage = {Usage, accounts: ctx.dopts[:accounts], host: "test", db: db}
    restart(ctx, usage: start_supervised!(usage, id: make_ref()))
    Agent.update(ctx.clock, fn _ -> bound - 1 end)
    cue(ctx, current(ctx))
    assert %{status: "waiting"} = get(ctx, id)

    Agent.update(ctx.clock, fn _ -> bound end)
    cue(ctx, current(ctx))
    assert %{status: "refused", reason: reason} = get(ctx, id)
    assert reason == CodingAgentFramework.Store.text({:unchecked, bound})
    assert session_row(ctx, "app-unit-one") == nil
  end

  # F-932: with no cue from outside, the one wake does it: a waiting row past its deadline wakes
  # at its bound and is given up. The clock moves with real time from the test's offset, as the
  # wake's timer does.
  test "a waiting start whose checks cannot tell is given up at its bound with no cue", ctx do
    until = limit(ctx, 3_600)
    assert {:ok, %{id: id, waiting: ^until}} = start(ctx, "app", "unit/one")

    t0 = System.monotonic_time(:millisecond)
    moving = fn -> Agent.get(ctx.clock, & &1) + System.monotonic_time(:millisecond) - t0 end
    to_deadline = until + 120_000 - moving.()
    Agent.update(ctx.clock, &(&1 + to_deadline))
    busy = fn _ -> {:unknown, :store_busy} end
    restart(ctx, clock: moving, usable: busy, check_wait: @subject_check_wait)

    refused = fn ->
      case get(ctx, id) do
        %{status: "refused"} = row -> {:ok, row}
        row -> {:waiting, row.status}
      end
    end

    assert {:ok, %{reason: reason}} = await(refused, scaled(10_000))
    assert reason == CodingAgentFramework.Store.text({:unchecked, until + 120_000 + 500})
  end

  # F-1074 (`Stall.tla`'s KeptForMains and StartsOnRoom): the accounts `kept:` answers are left out of
  # every pick, read at each.
  test "a start waits while the only account is kept for the mains, and starts once it is not",
       ctx do
    kept = keeping(ctx, {:ok, ["work"]})

    assert {:ok, %{id: id, waiting: nil, reason: {:kept_for_mains, nil}, session_id: nil}} =
             start(ctx, "app", "unit/one")

    now = Agent.get(ctx.clock, & &1)
    assert %{status: "waiting", until: nil, tell: "main", reason: reason} = row = get(ctx, id)
    assert reason == ~s(["kept_for_mains",null]) and row.deadline == now + 300_000
    {:ok, state} = Delegates.fix_state(current(ctx), "main", "app-unit-one")
    assert %{until: nil, reason: ^reason} = state

    # A person's `wait` stands at the next picks, and an unknown answer picks nothing.
    assert {:ok, :waiting} = Delegates.answer_wait(current(ctx), id, "wait", "sam")
    tick(ctx, 300_000)
    cue(ctx, current(ctx))
    assert %{status: "waiting", waited: "sam", deadline: later} = get(ctx, id)
    assert later == now + 600_000
    Agent.update(kept, fn _ -> {:unknown, :asked_badly} end)
    cue(ctx, current(ctx))
    assert %{status: "waiting"} = get(ctx, id)

    # A main left the account, or the setting is true again: the next pass starts it.
    Agent.update(kept, fn _ -> {:ok, []} end)
    Delegates.cue(current(ctx), %{topic: "usable", ids: []})
    assert {:ok, %{report: "taken", reason: nil}} = cue_until(ctx, id, &(&1.status == "finished"))
    assert %{account: "work"} = session_row(ctx, "app-unit-one")
  end

  test "a start waits for the other account's room, and its reason follows what holds it", ctx do
    two_accounts(ctx, [])
    kept = keeping(ctx, {:ok, ["side"]}, accounts: two(ctx))
    until = limit(ctx, 3_600)
    why = {:kept_for_mains, until}
    assert {:ok, %{id: id, waiting: ^until, reason: ^why}} = start(ctx, "app", "unit/one")

    # Kept no more, but not usable: the row waits for the limit's reset as any other.
    Agent.update(kept, fn _ -> {:ok, []} end)

    flagged = fn a ->
      if a == "side", do: {:refused, :flagged}, else: Accounts.ready(two(ctx), a)
    end

    kept = keeping(ctx, {:ok, []}, accounts: two(ctx), usable: flagged)
    cue(ctx, current(ctx))
    margin = until + 120_000
    assert %{status: "waiting", reason: nil, until: ^until, deadline: ^margin} = get(ctx, id)

    # Then a main takes the account too.
    Agent.update(kept, fn _ -> {:ok, ["work"]} end)
    cue(ctx, current(ctx))
    assert %{status: "waiting", reason: ~s(["kept_for_mains",null]), until: nil} = get(ctx, id)
  end

  test "a start whose kept accounts cannot be read is unknown, and writes no row", ctx do
    keeping(ctx, {:unknown, {:bad_answer, App, nil}})
    assert {:unknown, _} = start(ctx, "app", "unit/one")
    assert Table.latest_of(ctx.dtable, "test", "app-unit-one") == nil
  end

  # With no cue at all, the row's own deadline is the bound.
  test "a start kept waiting asks again by itself within check_wait", ctx do
    t0 = System.monotonic_time(:millisecond)
    base = Agent.get(ctx.clock, & &1)
    moving = fn -> base + System.monotonic_time(:millisecond) - t0 end
    kept = keeping(ctx, {:ok, ["work"]}, clock: moving, check_wait: @subject_check_wait)
    assert {:ok, %{id: id, waiting: nil}} = start(ctx, "app", "unit/one")
    Agent.update(kept, fn _ -> {:ok, []} end)

    left = fn ->
      case get(ctx, id).status do
        "waiting" -> :waiting
        status -> {:ok, status}
      end
    end

    assert {:ok, _} = await(left, scaled(10_000))
  end

  @tag :on_host
  test "a start on a host whose lent accounts are all kept is refused at once", ctx do
    kept = start_supervised!({Agent, fn -> {:ok, ["work"]} end}, id: make_ref())
    read = fn -> Agent.get(kept, & &1) end
    db = with_host(%{ctx | dopts: Keyword.put(ctx.dopts, :kept, read)})
    assert start_with(ctx, host: "mac") == {:refused, {:kept_for_mains, nil}}
    Agent.update(kept, fn _ -> {:ok, []} end)
    assert {:ok, %{start_id: id, account: "work"}} = start_with(ctx, host: "mac")
    over(db, id)
  end

  test "a delegate on a kept account resumes there after a kill", ctx do
    keeping(ctx, {:ok, []})
    hold(ctx)
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    keeping(ctx, {:ok, ["work"]})
    kill_delegate(ctx, id, [])
    File.rm!(Path.join(ctx.dir, "hold"))
    {:ok, _} = resumed(ctx, id)
    assert {:ok, %{resumes: 1}} = cue_until(ctx, id, &(&1.status == "finished"))
    assert %{account: "work"} = Agents.get(ctx.agents, name)
  end

  # Its own account refused, a resume picks as a start does: never one kept for the mains.
  test "a resume that must leave its account does not go to a kept one, and says so", ctx do
    flags = two_accounts(ctx, ["side"])
    hold(ctx)
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    kill_delegate(ctx, id, [])

    usable = fn a ->
      if a in Agent.get(flags, & &1), do: {:refused, :flagged}, else: Accounts.ready(two(ctx), a)
    end

    Agent.update(flags, fn _ -> ["work"] end)
    keeping(ctx, {:ok, ["side"]}, accounts: two(ctx), usable: usable)

    failed = fn ->
      Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
      Sessions.viewer_argv(ctx.sessions, name)
      cue(ctx, current(ctx))
      if get(ctx, id).status == "failed", do: {:ok, :failed}, else: get(ctx, id)
    end

    assert {:ok, _} = await(failed, scaled(10_000))
    assert %{account: "work"} = Agents.get(ctx.agents, name)
    said = &(&1.kind == "notice" and &1.text =~ "accounts are kept for them")
    assert {:ok, _} = await(fn -> ok(Enum.find(rows(ctx), said)) end)
  end

  # F-503b, fact 8 (`Stall.tla`'s Stop): a start answered `wait` has no prompt left to leave,
  # and its parent's stop is its way out. A waiting start holds its place under its parent's
  # cap (`holding/3`), so the stop frees that seat; the branch then starts again as a new row.
  test "a parent stops its start waiting at a usage limit, and the branch starts again", ctx do
    until = limit(ctx, 2 * 86_400)
    assert {:ok, %{id: id, waiting: ^until}} = start(ctx, "app", "unit/one")
    assert {:ok, :waiting} = Delegates.answer_wait(current(ctx), id, "wait", "sam")

    assert {:refused, {:cap, 1, [%{name: "app-unit-one", why: :waiting}]}} =
             start(ctx, "app", "unit/two")

    assert {:ok, state} = Delegates.fix_state(current(ctx), "main", "app-unit-one")
    assert %{id: ^id, status: "waiting", until: ^until} = state
    assert :ok = Delegates.fix_check(:end, state)
    assert {:refused, {:not_started, "waiting"}} = Delegates.fix_check(:interrupt, state)
    assert {:ok, "main"} = Delegates.waiting(current(ctx), "app-unit-one")

    assert {:refused, {:no_delegate, "app-unit-one"}} =
             Delegates.fix_state(current(ctx), "other", "app-unit-one")

    assert {:ok, :stopped} = Delegates.fix(current(ctx), "main", "app-unit-one", :end, state)
    assert %{status: "refused", reason: "stopped", tell: nil} = get(ctx, id)
    assert {:refused, {:no_delegate, _}} = Delegates.waiting(current(ctx), "app-unit-one")

    # The seat is free: another branch's start is no longer refused at the cap, and waits.
    assert {:ok, %{id: two, waiting: ^until}} = start(ctx, "app", "unit/two")
    assert {:ok, "main"} = Delegates.waiting(current(ctx), "app-unit-two")
    {:ok, state} = Delegates.fix_state(current(ctx), "main", "app-unit-two")
    assert {:ok, :stopped} = Delegates.fix(current(ctx), "main", "app-unit-two", :end, state)
    assert %{status: "refused", reason: "stopped"} = get(ctx, two)

    # The name is free: a new start of the branch waits as a row of its own.
    assert {:ok, %{id: again, waiting: ^until}} = start(ctx, "app", "unit/one")
    assert again != id
  end

  # F-503b, fact 8 (`Stall.tla`'s Recheck and StartsOnRoom): an account whose record reads room
  # again starts every waiting row on the host at the next `usage` cue, under any parent and
  # project, not at a reset two days away.
  test "every start waiting at a usage limit starts once the account's record reads room", ctx do
    projects = Map.put(ctx.dopts[:projects], "lib", %{ctx.dopts[:projects]["app"] | name: "lib"})
    restart(ctx, projects: projects)
    until = limit(ctx, 2 * 86_400)
    assert {:ok, %{id: id, waiting: ^until}} = start(ctx, "app", "unit/one")
    assert {:ok, :waiting} = Delegates.answer_wait(current(ctx), id, "wait", "sam")

    # Another parent's start in another project, parked at the same limit, its prompt open.
    assert {:ok, %{id: other, waiting: ^until}} =
             Delegates.start_delegate(current(ctx), "other", "lib", "unit/two", "opus", "Go.")

    assert {:ok, "other"} = Delegates.waiting(current(ctx), "lib-unit-two")
    cue(ctx, current(ctx))
    assert %{status: "waiting"} = get(ctx, id)
    assert %{status: "waiting"} = get(ctx, other)

    # A reading of the same window under its limit drops the account's limit (F-498b).
    window = %{"five_hour" => %{"utilization" => 0.2, "resetsAt" => div(until, 1000)}}

    fact = %{
      at: System.os_time(:millisecond) + 1,
      evidence: %{"source" => "test"},
      windows: window
    }

    {:ok, _} = Usage.take(Keyword.fetch!(ctx.dopts, :usage), "work", fact)
    Delegates.cue(current(ctx), %{topic: "usage:test:work", ids: []})

    assert {:ok, %{report: "taken"}} = cue_until(ctx, id, &(&1.status == "finished"))
    assert Agent.get(ctx.clock, & &1) < until
    assert {:ok, %{report: "taken"}} = cue_until(ctx, other, &(&1.status == "finished"))
    assert %{parent: "other"} = session_row(ctx, "lib-unit-two")
    {:ok, notice} = await(fn -> ok(waited_notice(ctx)) end)
    assert notice.text =~ "has started"
  end

  # Limit.tla's AnswerLeave (F-196): the row refused `left`, and its parent told.
  test "a start waiting at a usage limit that a person leaves is refused, left", ctx do
    limit(ctx, 3_600)
    assert {:ok, %{id: id}} = start(ctx, "app", "unit/one")
    assert {:refused, {:bad, :choice}} = Delegates.answer_wait(current(ctx), id, "go", "sam")
    assert {:ok, :left} = Delegates.answer_wait(current(ctx), id, "leave", "sam")
    assert {:refused, :settled} = Delegates.answer_wait(current(ctx), id, "wait", "sam")
    assert {:refused, :no_start} = Delegates.answer_wait(current(ctx), id + 1, "wait", "sam")
    {:ok, notice} = await(fn -> ok(waited_notice(ctx)) end)
    assert notice.text =~ "did not start: left" and notice.wake == 1
    assert %{status: "refused", reason: "left", tell: nil} = get(ctx, id)
    assert session_row(ctx, "app-unit-one") == nil
  end

  # F-391 (F-390's new-1): a waiting row whose kept bytes do not read as a request is refused
  # `{:request, :unreadable}` at its repick, with one warning naming its id, not
  # `{:unknown_project, nil}`. Two such rows: a term that is not a map, and bytes that are no
  # term. A request with a key only a later build knows is read without that key (F-978).
  test "a waiting start whose kept request does not read is refused for that", ctx do
    {later, _name} = unseen(%{project: "app", later: 1}, :later)
    assert {:ok, %{project: "app", brief: nil}} = Table.request(%{id: 3, start: later})
    bad = [:erlang.term_to_binary([:not, :a, :map]), "not a term"]

    {ids, log} =
      CodingAgentFramework.TestLog.with_log(fn ->
        ids = for {bytes, n} <- Enum.with_index(bad), do: kept(ctx, "unit/u#{n}", bytes)

        for id <- ids do
          assert {:ok, row} = cue_until(ctx, id, &(&1.status == "refused"))
          assert row.reason == CodingAgentFramework.Store.text({:request, :unreadable})
        end

        # A pass after the refusals: each is warned of once.
        cue(ctx, current(ctx))
        ids
      end)

    for id <- ids do
      assert [_] = Regex.scan(~r/start #{id}'s kept request is unreadable/, log)
    end
  end

  # A waiting row due now, with no parent to tell, whose `start` column holds `bytes` as they
  # are. `Table.waiting/2` writes a request it encodes itself, so the bytes go in by a second
  # write; the running Delegates is suspended across both, or a pass that comes between reads
  # the empty request and refuses the row `{:unknown_project, nil}`.
  defp kept(ctx, branch, bytes) do
    name = "app-" <> String.replace(branch, "/", "-")
    keys = %{host: "test", name: name, branch: branch, model: "sonnet", brief_uuid: name}
    row = Map.merge(keys, %{deadline: 0, until: 0, start: %{}})
    delegates = current(ctx)
    :ok = :sys.suspend(delegates)

    try do
      id = Table.waiting(ctx.dtable, row)
      :ok = Table.update(ctx.dtable, id, start: {:blob, bytes})
      id
    after
      :ok = :sys.resume(delegates)
    end
  end

  # F-391: a kept request read back whole is unchanged; one with a key `Table` does not list
  # keeps its known keys and names the key it drops, not silently.
  test "a waiting start's kept request reads back whole, and an unknown key is named" do
    kept = %{parent: "main", project: "app", options: [x: 1], brief: "Go.", how: :tmux, meta: %{}}
    # A queued start's request names its account too (F-646).
    kept = Map.put(kept, :account, "work")
    bytes = :erlang.term_to_binary(kept)

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        assert {:ok, ^kept} = Table.request(%{id: 51, start: bytes})
      end)

    refute log =~ "drops keys"
    bytes = :erlang.term_to_binary(Map.put(kept, :gone, 1))

    log =
      CodingAgentFramework.TestLog.capture_log(fn ->
        assert {:ok, ^kept} = Table.request(%{id: 52, start: bytes})
      end)

    assert log =~ "start 52's kept request drops keys [:gone]"
  end

  test "no delegate starts under a parent a move drains", ctx do
    id = Sessions.Table.declare(ctx.table, "test", "main", "app")
    :ok = Sessions.Table.update(ctx.table, id, move: "draining")
    assert {:refused, {:moving, "main"}} = start(ctx, "app", "unit/one")
    assert [] = Table.latest(ctx.dtable, "test")

    :ok = Sessions.Table.update(ctx.table, id, move: nil)
    assert {:ok, %{name: "app-unit-one"}} = start(ctx, "app", "unit/one")
  end

  test "a kill before the last reply is resumed once, after Sessions' row ends, and finishes",
       ctx do
    # KillSeen waits for Sessions' row to end (RunningSettled, F-61); then the resume, counted
    # first, with a message of its own since the brief went in; Called, CallAnswered,
    # InputWritten under that uuid, StopHandled. The kill is a row in Acts before the resume
    # (F-202), and the resume's claim is one after it.
    acts = with_acts(ctx)
    hold(ctx)
    assert {:ok, %{id: id, brief_uuid: u}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    kill_delegate(ctx, id, [])

    # Sessions has not settled its row yet: it still says running, so nothing is asked, and no
    # kill is recorded until the row decides.
    assert %{status: "running"} = session_row(ctx, "app-unit-one")
    cue(ctx, current(ctx))

    assert %{status: "running", resumes: 0, resume_uuid: nil, report: "none"} =
             Table.get(ctx.dtable, id)

    assert [] = own_acts(acts)

    File.rm!(Path.join(ctx.dir, "hold"))
    {:ok, _} = resumed(ctx, id)

    assert {:ok, %{report: "taken", text: text, resumes: 1, resume_uuid: r, taken_by: "result"}} =
             cue_until(ctx, id, &(&1.status == "finished"))

    key = "killed:test:#{id}:0"

    assert [
             %{act: "killed", target: "app-unit-one", state: ^key, outcome: "verified"},
             %{act: "resume", state: resume}
           ] = own_acts(acts)

    assert %{"delegate" => ^id, "resumes" => 0} = JSON.decode!(resume)

    # The word to go on was Mailbox's row, from framework, and the report is still the reply to
    # the brief.
    assert is_binary(r) and r != u
    assert [%{kind: "resume", from_agent: "framework"}] = Enum.filter(rows(ctx), &(&1.uuid == r))
    assert text == "done #{r}"
    assert {:ok, %{kind: "reply"}} = Mailbox.answer_to(ctx.mailbox, u)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}", "message #{r}"]
  end

  # F-209 (F-207's new-2; Move.tla's CopyAsked, ResumeCopy, ResumeCopied, NoResumeOnRefused):
  # the app flags the account the delegate ran on after its kill, so its resume goes to the
  # account the pick finds, its conversation copied there first, an act `copy`.
  test "a resume on an account the app flags moves: copied to the picked account, resumed there",
       ctx do
    acts = with_acts(ctx)
    flags = two_accounts(ctx, ["side"], acts: acts.pid)
    hold(ctx)

    assert {:ok, %{id: id, name: name, account: "work", brief_uuid: u}} =
             start(ctx, "app", "unit/one")

    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    %{session_id: sid, cwd: cwd} = Agents.get(ctx.agents, name)
    from = conversation(ctx, "work", cwd, sid)
    kill_delegate(ctx, id, [])

    Agent.update(flags, fn _ -> ["work"] end)
    File.rm!(Path.join(ctx.dir, "hold"))
    {:ok, _} = resumed(ctx, id)

    assert {:ok, %{report: "taken", resumes: 1, resume_uuid: r}} =
             cue_until(ctx, id, &(&1.status == "finished"))

    # The agent row runs on `side` now, under the same session id, from the copy.
    assert %{account: "side", session_id: ^sid} = Agents.get(ctx.agents, name)
    dir = side_dir(ctx)
    {:ok, copy} = Transcripts.path(dir, cwd, sid)
    assert File.read!(copy) == File.read!(from)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}", "message #{r}"]

    assert [
             %{act: "killed"},
             %{act: "resume"},
             %{act: "copy", target: "agent:" <> ^name, outcome: "verified", detail: detail}
           ] = Enum.sort_by(own_acts(acts), & &1.id)

    assert %{"from" => "work", "to" => "side", "session_id" => ^sid} = JSON.decode!(detail)
  end

  # F-932: a check that could not tell decides nothing. The start is unknown and writes no row,
  # and the same start (parent, project, branch) sent again starts one delegate.
  test "a start whose account could not be checked is unknown, and sent again starts one", ctx do
    answer = start_supervised!({Agent, fn -> {:unknown, :store_busy} end}, id: make_ref())
    accounts = ctx.dopts[:accounts]

    usable = fn name ->
      with :ok <- Agent.get(answer, & &1), do: Accounts.ready(accounts, name)
    end

    restart(ctx, usable: usable)

    assert start(ctx, "app", "unit/one") ==
             {:unknown, {:none_usable, %{"work" => {:unknown, :store_busy}}}}

    assert Table.rows(ctx.dtable, "test") == []

    Agent.update(answer, fn _ -> :ok end)
    assert {:ok, %{name: name, account: "work"}} = start(ctx, "app", "unit/one")
    assert [%{name: ^name}] = Table.rows(ctx.dtable, "test")
  end

  # F-209: with every account refused, the resume is refused with its own account's reason, the
  # app's: the delegate is not resumed, its row failed, and the refusal is its parent's report.
  test "a resume with no account usable is refused with the app's reason, and nothing resumes",
       ctx do
    flags = two_accounts(ctx, ["side"])
    hold(ctx)

    assert {:ok, %{id: id, name: name, account: "work", brief_uuid: u}} =
             start(ctx, "app", "unit/one")

    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    kill_delegate(ctx, id, [])

    Agent.update(flags, fn _ -> ["work", "side"] end)
    File.rm!(Path.join(ctx.dir, "hold"))

    assert {:ok, %{status: "failed", resumes: 0, report: "taken", text: text}} =
             settled(ctx, id, &(&1.status == "failed"))

    assert text =~ ~s({:app, "flagged work"})

    assert {:ok, %{kind: "notice", from: "framework", to: "main"}} =
             Mailbox.answer_to(ctx.mailbox, u)

    assert %{account: "work", status: "stopped"} = Agents.get(ctx.agents, name)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}"]
  end

  # F-1080: the pick of another account names the model the resume launches on.
  test "a resume that leaves its account passes over one full for its model", ctx do
    {flags, usage} = three_accounts(ctx)
    {id, name} = held_at_low(ctx)
    model_full(ctx, usage, "side", "opus")
    lose_flagged(ctx, flags, id, name)
    {:ok, _} = resumed(ctx, id)
    assert %{account: "spare"} = Agents.get(ctx.agents, name)
  end

  test "after a switch of model, the resume's pick reads the new model's window", ctx do
    {flags, usage} = three_accounts(ctx)
    {id, name} = held_at_low(ctx)
    switch(ctx, name, {:model, "sonnet"})
    model_full(ctx, usage, "side", "sonnet")
    model_full(ctx, usage, "spare", "opus")
    lose_flagged(ctx, flags, id, name)
    {:ok, _} = resumed(ctx, id)
    assert %{account: "spare"} = Agents.get(ctx.agents, name)
  end

  test "a resume with no other account with room for its model is refused", ctx do
    {flags, usage} = three_accounts(ctx)
    {id, name} = held_at_low(ctx)
    model_full(ctx, usage, "side", "opus")
    model_full(ctx, usage, "spare", "opus")
    lose_flagged(ctx, flags, id, name)

    assert {:ok, %{resumes: 0, text: text}} = settled(ctx, id, &(&1.status == "failed"))
    assert text =~ "allowance"
    assert %{account: "work", status: "stopped"} = Agents.get(ctx.agents, name)
  end

  # F-209: an account the app does not flag keeps its resume, as before: no copy, no move.
  test "a resume on an account the app does not flag runs there, with no copy", ctx do
    acts = with_acts(ctx)
    _flags = two_accounts(ctx, ["side"], acts: acts.pid)
    hold(ctx)

    assert {:ok, %{id: id, name: name, account: "work", brief_uuid: u}} =
             start(ctx, "app", "unit/one")

    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    %{session_id: sid, cwd: cwd} = Agents.get(ctx.agents, name)
    conversation(ctx, "work", cwd, sid)
    kill_delegate(ctx, id, [])

    File.rm!(Path.join(ctx.dir, "hold"))
    {:ok, _} = resumed(ctx, id)
    assert {:ok, %{report: "taken", resumes: 1}} = cue_until(ctx, id, &(&1.status == "finished"))

    assert %{account: "work", session_id: ^sid} = Agents.get(ctx.agents, name)
    dir = side_dir(ctx)
    {:ok, copy} = Transcripts.path(dir, cwd, sid)
    refute File.exists?(copy)
    assert ["killed", "resume"] = Enum.map(Enum.sort_by(own_acts(acts), & &1.id), & &1.act)
  end

  # F-209: the word to go on after a limit chooses its account as a resume after a kill does:
  # with every account refused, `go_on/5` is refused with the app's reason, the row still running
  # at its limit and nothing resumed.
  test "a word to go on with no account usable is refused with the app's reason", ctx do
    flags = two_accounts(ctx, ["side"])
    File.write!(Path.join(ctx.dir, "limit"), "1800000000")
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &(&1.gone and &1.last_result.api_error == "usage_limit_reached"))

    {:ok, _} =
      await(fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        cue(ctx, current(ctx))
        if Agents.free?(Agents.get(ctx.agents, name)), do: {:ok, :exited}
      end)

    Agent.update(flags, fn _ -> ["work", "side"] end)
    key = "limit:#{name}:1800000000"

    assert Delegates.go_on(current(ctx), name, "Go on.", key) ==
             {:refused, {:app, "flagged work"}}

    assert %{status: "running", resumes: 0, report: "none"} = Table.get(ctx.dtable, id)
    assert %{account: "work"} = Agents.get(ctx.agents, name)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}"]
  end

  # Limit.tla's Report and Deliver (F-186's new-1): the stand-in plays F-181's measured headless
  # hit, so the turn ends with a result at the limit and the process exits 1. That is no report
  # and no kill; at the reset the healer's word goes on with the brief's turn, by a resume
  # `resumes` does not count, and that turn's result is the report.
  test "a turn at a usage limit is no report; its word resumes it, not counted as a kill", ctx do
    limit = Path.join(ctx.dir, "limit")
    File.write!(limit, "1800000000")
    # The process exits at once after the hit, its init already written: the init confirms the
    # start all the same (F-187's new-4, F-191).
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &(&1.gone and &1.last_result.api_error == "usage_limit_reached"))

    {:ok, _} =
      await(fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        cue(ctx, current(ctx))
        if session_row(ctx, name).status == "stopped", do: {:ok, :exited}
      end)

    cue(ctx, current(ctx))
    assert %{status: "running", resumes: 0, report: "none"} = Table.get(ctx.dtable, id)
    assert {:refused, :no_answer} = Mailbox.answer_to(ctx.mailbox, u)

    assert {:refused, {:no_delegate, "app-x"}} =
             Delegates.go_on(current(ctx), "app-x", "Go.", "k")

    # The reset passed: the word is stored once, under its key's uuid, and is the first line.
    File.rm!(limit)
    key = "limit:#{name}:1800000000"
    w = Turn.word_uuid(key)
    assert {:ok, %{session_id: _}} = Delegates.go_on(current(ctx), name, "Go on.", key)

    assert {:ok, %{report: "taken", text: text, resumes: 0, resume_uuid: ^w}} =
             cue_until(ctx, id, &(&1.status == "finished"))

    assert text == "done #{w}"
    assert {:ok, %{kind: "reply"}} = Mailbox.answer_to(ctx.mailbox, u)
    assert [%{kind: "resume", from_agent: "framework"}] = Enum.filter(rows(ctx), &(&1.uuid == w))
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}", "message #{w}"]
    assert {:refused, {:status, "finished"}} = Delegates.go_on(current(ctx), name, "Go on.", key)
  end

  # F-570, `Login.tla` with `Headless`: Read marks the account once and fails the turn, never a
  # report (NoReportLoggedOut); its parent is told in a notice. The stand-in plays an assumed
  # shape: no headless lost login was captured.
  for reason <- [:expired, :logged_out] do
    test "a headless turn that ends on a lost login (#{reason}) fails and marks its account once",
         ctx do
      me = self()
      reason = unquote(reason)
      db = Path.join(ctx.dir, "caf.db")
      said = {:ok, %{status: 0, output: ~s({"loggedIn": true})}}
      lopts = [accounts: ctx.dopts[:accounts], host: "test", db: db, run: fn _ -> said end]
      logins = start_supervised!({Logins, lopts})

      lost = fn account, why ->
        send(me, {:lost, account, why})
        Logins.lost(logins, account, why, timeout: scaled(5_000))
      end

      restart(ctx, logged_out: lost)
      File.write!(Path.join(ctx.dir, "logged_out"), Atom.to_string(reason))
      assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")

      reason_text = ~s(["logged_out","#{reason}"])

      assert {:ok, %{report: "taken", reason: ^reason_text, text: text}} =
               cue_until(ctx, id, &(&1.status == "failed"))

      assert text =~ "Delegate #{name} stopped: account work lost its login (#{reason})"
      assert text =~ "No report will come."

      assert {:ok, %{kind: "notice", from: "framework", to: "main"}} =
               Mailbox.answer_to(ctx.mailbox, u)

      assert_received {:lost, "work", ^reason}
      {:ok, conn} = Logins.Table.open(db)
      problem = Atom.to_string(reason)
      assert [%{account: "work", state: "lost", problem: ^problem}] = Logins.Table.refused(conn)

      # Later cues read the failed row and mark nothing again; nothing more went in.
      cue(ctx, current(ctx))
      cue(ctx, current(ctx))
      refute_received {:lost, _, _}
      assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}"]
    end
  end

  # F-893: a process with its hooks off, as `--bare` runs it, also ends on "Not logged in". The
  # account's login is fine, so nothing marks it, and the start fails by its own name.
  test "a start with its hooks off that ends on a lost login marks no account", ctx do
    restart(ctx, logged_out: told_lost())
    hooks_off(ctx)

    assert {:refused, {:hooks_off, "2.1.354"}} = start(ctx, "app", "unit/one")
    why = ~s(["hooks_off","2.1.354"])
    assert [%{id: id, status: "refused", reason: ^why}] = Table.latest(ctx.dtable, "test")

    # The process exited by itself; its agent row ends once free, and the start is not retried.
    assert {:ok, _} = await(fn -> ended_agent(ctx, "app-unit-one") end, scaled(10_000))
    assert %{status: "refused", resumes: 0} = Table.get(ctx.dtable, id)
    assert ["message " <> _] = HeadlessStandIn.taken(ctx.dir)
    refute_received {:lost, _, _}
  end

  test "a lost login is read only once its start is confirmed", ctx do
    restart(ctx, logged_out: told_lost())

    assert {:ok, %{id: id, name: name, brief_uuid: u}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "retry")

    # The stand-in leaves this turn open, so the start is unconfirmed before the turn's end.
    %{session: sid} = stream_row(ctx, id, &is_map(&1.retrying))
    agent = session_row(ctx, name).id
    :ok = Sessions.Table.update(ctx.table, agent, status: "unknown")

    text = "Not logged in · Please run /login"
    content = [%{type: "text", text: text}]
    said = %{type: "assistant", error: "authentication_failed", message: %{content: content}}
    ended = %{type: "result", subtype: "success", is_error: true, result: text, uuid: "r-#{u}"}
    lines = [said, Map.put(ended, :user_message_uuids, [u])]
    log = Path.join(Stream.dir(ctx.dir, sid), "events.jsonl")
    File.write!(log, Enum.map(lines, &[JSON.encode!(&1), "\n"]), [:append])
    stream_row(ctx, id, & &1.idle)

    # Both statuses of a start that `Sessions` has not judged.
    for status <- ~w(unknown starting) do
      :ok = Sessions.Table.update(ctx.table, agent, status: status)
      cue(ctx, current(ctx))
      assert %{status: "running"} = Table.get(ctx.dtable, id)
      refute_received {:lost, _, _}
    end

    :ok = Sessions.Table.update(ctx.table, agent, status: "running")
    assert {:ok, _} = cue_until(ctx, id, &(&1.status == "failed"))
    assert_received {:lost, "work", :logged_out}
  end

  test "a resume with its hooks off fails the row by that name and marks no account", ctx do
    restart(ctx, logged_out: told_lost())
    limit = Path.join(ctx.dir, "limit")
    File.write!(limit, "1800000000")
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")

    {:ok, _} =
      await(fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        cue(ctx, current(ctx))
        if session_row(ctx, name).status == "stopped", do: {:ok, :exited}
      end)

    File.rm!(limit)
    hooks_off(ctx)
    key = "limit:#{name}:1800000000"

    assert {:refused, {:hooks_off, "2.1.354"}} =
             Delegates.go_on(current(ctx), name, "Go on.", key)

    # The row runs on after a refused word, so this settle reads the turn that ended logged out.
    assert {:ok, %{reason: why, text: text, resumes: 0}} =
             cue_until(ctx, id, &(&1.status == "failed"))

    assert why == ~s(["hooks_off","2.1.354"])
    assert text =~ "Delegate #{name} was ended at its start: Claude Code 2.1.354 ran without"
    assert {:ok, %{kind: "notice", to: "main"}} = Mailbox.answer_to(ctx.mailbox, u)
    cue(ctx, current(ctx))
    refute_received {:lost, _, _}
    assert ["message " <> ^u, _word] = HeadlessStandIn.taken(ctx.dir)
  end

  # F-582, `Login.tla`'s Resume with `Headless`: the parent's resume is the way back, and caf
  # resumes nothing by itself. While the account is marked, the resume is refused and nothing
  # changes; once a check clears the mark, it resumes once, and its word runs on the new login.
  test "a delegate failed on a lost login resumes once, by its parent, after the mark clears",
       ctx do
    db = Path.join(ctx.dir, "caf.db")
    said = {:ok, %{status: 0, output: ~s({"loggedIn": true})}}
    accounts = ctx.dopts[:accounts]
    lopts = [accounts: accounts, host: "test", db: db, run: fn _ -> said end]
    logins = start_supervised!({Logins, lopts})
    lost = &Logins.lost(logins, &1, &2, timeout: scaled(5_000))
    restart(ctx, logged_out: lost, usable: &Logins.usable(logins, accounts, &1))
    File.write!(Path.join(ctx.dir, "logged_out"), "expired")
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    assert {:ok, %{text: text}} = cue_until(ctx, id, &(&1.status == "failed"))
    assert text =~ "Once the account is logged in again, resume it, once, to go on."

    # The stand-in's process exits after its lost turn; the parent resumes once it is free.
    assert {:ok, %{logged_out: true} = state} = await(fn -> freed(ctx, name) end, scaled(10_000))
    assert {:refused, {:login, :lost}} = Delegates.fix(current(ctx), "main", name, :resume, state)
    assert %{status: "failed", resumes: 0} = Table.get(ctx.dtable, id)

    # The new login: the check reads it, and the stand-in's next request takes it up.
    assert :ok = Logins.recheck(logins, "work")
    File.rm!(Path.join(ctx.dir, "logged_out"))
    assert {:ok, _} = Delegates.fix(current(ctx), "main", name, :resume, state)

    assert {:ok, %{resumes: 1, reason: nil}} = cue_until(ctx, id, &(&1.status == "finished"))
    assert ["message " <> ^u, _word] = HeadlessStandIn.taken(ctx.dir)
    assert {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert {:refused, _} = Delegates.fix(current(ctx), "main", name, :resume, state)
  end

  test "a delegate's own options are checked, kept on its row, and given again on its resume",
       ctx do
    start = &Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.", &1)
    bad = {:bad_option, :disallowed_tools, {:bad_pattern, "-x"}}
    assert start.(options: %{"disallowed_tools" => ["-x"]}) == {:refused, bad}
    assert Table.rows(ctx.dtable, "test") == []
    hold(ctx)
    options = %{"env" => %{"APP_MODE" => "review"}, "disallowed_tools" => ["WebFetch"]}
    assert {:ok, %{id: id, name: name, session_id: sid, brief_uuid: u}} = start.(options: options)
    kept = session_row(ctx, name).options
    assert {:ok, %{env: %{"APP_MODE" => "review"}}} = Options.decode(kept)

    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    kill_delegate(ctx, id, [])
    File.rm!(Path.join([ctx.dir, "argv", sid]))
    File.rm!(Path.join(ctx.dir, "hold"))
    {:ok, _} = resumed(ctx, id)
    {:ok, again} = await(fn -> if a = HeadlessStandIn.argv(ctx.dir, sid), do: {:ok, a} end)
    assert ["--disallowedTools", "WebFetch", "--resume"] -- again == []
    assert session_row(ctx, name).options == kept
  end

  # F-915: before any row, brief or process.
  test "a delegate on a refused model is refused by name, with nothing written", ctx do
    delegates = restart(ctx, refused_models: ["fable"])
    model = "claude-fable-5-2"

    assert Delegates.start_delegate(delegates, "main", "app", "unit/one", model, "Go.") ==
             {:refused, {:model_refused, model}}

    assert Table.rows(ctx.dtable, "test") == []
    assert Enum.filter(rows(ctx), &(&1.kind == "brief")) == []
    assert session_row(ctx, "app-unit-one") == nil
    assert File.ls(Path.join(ctx.dir, "pids")) in [{:error, :enoent}, {:ok, []}]
  end

  # F-200: `--effort` after `--model` on the launch line, the level on the row, and the row's on
  # the resume; a level `claude --help` does not list is refused before any row.
  test "a delegate's effort is checked, a flag on its launch, kept on its row, given on its resume",
       ctx do
    start = &Delegates.start_delegate(ctx.delegates, "main", "app", "unit/one", "opus", "Go.", &1)

    for bad <- ["ultra", "HIGH", "", :high, 3, ["high"]] do
      assert start.(effort: bad) == {:refused, {:effort, bad}}
    end

    # Nothing was written for any of them: no row, no brief, no agent, no process.
    assert Table.rows(ctx.dtable, "test") == []
    assert Enum.filter(rows(ctx), &(&1.kind == "brief")) == []
    assert session_row(ctx, "app-unit-one") == nil
    assert File.ls(Path.join(ctx.dir, "pids")) in [{:error, :enoent}, {:ok, []}]

    hold(ctx)
    assert {:ok, %{id: id, name: name, session_id: sid, brief_uuid: u}} = start.(effort: "xhigh")
    assert %{effort: "xhigh", model: "opus"} = Table.get(ctx.dtable, id)
    # F-346: the agent row keeps it too, so a reader of `Sessions` sees it beside the model.
    assert %{effort: "xhigh", model: "opus"} = session_row(ctx, name)

    {:ok, first} = await(fn -> if a = HeadlessStandIn.argv(ctx.dir, sid), do: {:ok, a} end)
    assert ["--model", "opus", "--effort", "xhigh"] == Enum.slice(first, 2, 4)
    assert {:ok, launch} = Delegates.launch(current(ctx), name)
    assert launch[:effort] == "xhigh"

    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    kill_delegate(ctx, id, [])
    File.rm!(Path.join([ctx.dir, "argv", sid]))
    File.rm!(Path.join(ctx.dir, "hold"))
    {:ok, _} = resumed(ctx, id)
    {:ok, again} = await(fn -> if a = HeadlessStandIn.argv(ctx.dir, sid), do: {:ok, a} end)
    assert ["--effort", "xhigh", "--resume", sid] -- again == []
    assert Enum.slice(again, 2, 4) == ["--model", "opus", "--effort", "xhigh"]
    assert %{effort: "xhigh"} = session_row(ctx, name)
    assert %{effort: "xhigh"} = Table.get(ctx.dtable, id)
  end

  # F-508: a start that names no effort takes the instance's default, medium unless the app says.
  test "a delegate that names no effort launches at medium, kept on its row", ctx do
    assert {:ok, %{id: id, session_id: sid}} = start(ctx, "app", "unit/one")
    assert %{effort: "medium"} = Table.get(ctx.dtable, id)
    assert %{effort: "medium"} = session_row(ctx, Table.get(ctx.dtable, id).name)
    {:ok, first} = await(fn -> if a = HeadlessStandIn.argv(ctx.dir, sid), do: {:ok, a} end)
    assert ["--model", "opus", "--effort", "medium"] == Enum.slice(first, 2, 4)
  end

  test "with no default effort, a delegate that names none launches with no flag, and a resume names none either",
       ctx do
    restart(ctx, default_effort: nil)
    hold(ctx)
    assert {:ok, %{id: id, session_id: sid, brief_uuid: u}} = start(ctx, "app", "unit/one")
    assert %{effort: nil} = Table.get(ctx.dtable, id)
    assert %{effort: nil} = session_row(ctx, Table.get(ctx.dtable, id).name)
    {:ok, first} = await(fn -> if a = HeadlessStandIn.argv(ctx.dir, sid), do: {:ok, a} end)
    refute "--effort" in first

    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    kill_delegate(ctx, id, [])
    File.rm!(Path.join([ctx.dir, "argv", sid]))
    File.rm!(Path.join(ctx.dir, "hold"))
    {:ok, _} = resumed(ctx, id)
    {:ok, again} = await(fn -> if a = HeadlessStandIn.argv(ctx.dir, sid), do: {:ok, a} end)
    refute "--effort" in again
  end

  # F-200: Claude Code reads `includeGitInstructions ?? true`, so a delegate's settings file says
  # false unless the app's own settings for it say otherwise.
  test "a delegate's settings turn Claude Code's git instructions off by default", ctx do
    assert {:ok, %{session_id: sid}} = start(ctx, "app", "unit/one")
    assert %{"includeGitInstructions" => false} = launch_settings(ctx, sid)
  end

  test "an app's other settings for a delegate keep the default", ctx do
    deny = %{"permissions" => %{"deny" => ["Bash(git push *)"]}}
    assert {:ok, %{session_id: sid}} = start_with(ctx, options: %{settings: deny})
    assert %{"includeGitInstructions" => false} = launch_settings(ctx, sid)

    assert launch_settings(ctx, sid)["permissions"] ==
             Map.put(deny["permissions"], "allow", ["Artifact", "mcp__caf__screen"])
  end

  test "an app that wants a delegate's git instructions back sets true, which wins", ctx do
    own = %{settings: %{"includeGitInstructions" => true}}
    assert {:ok, %{session_id: sid}} = start_with(ctx, options: own)
    assert %{"includeGitInstructions" => true} = launch_settings(ctx, sid)
  end

  test "a second kill before the last reply is the report, never resumed again", ctx do
    # KillSeen twice: the first resumed, the second failed with its text held as the report.
    # Each kill is a row of its own in Acts (F-202), the second's key its one resume.
    acts = with_acts(ctx)
    hold(ctx)
    assert {:ok, %{id: id, brief_uuid: u}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    killed = kill_delegate(ctx, id, [])
    {:ok, %{resume_uuid: r}} = resumed(ctx, id)

    stream_row(ctx, id, &(&1.messages[r].state == :delivered))
    kill_delegate(ctx, id, killed)

    assert {:ok, %{report: "taken", text: text, resumes: 1, taken_by: nil}} =
             cue_until(ctx, id, &(&1.status == "failed"))

    assert text =~ "killed twice"

    assert [
             %{act: "killed", state: "killed:test:" <> first, detail: d0},
             %{act: "resume"},
             %{act: "killed", state: "killed:test:" <> second, detail: d1}
           ] = own_acts(acts)

    assert {first, second} == {"#{id}:0", "#{id}:1"}
    assert [%{"resumes" => 0}, %{"resumes" => 1}] = Enum.map([d0, d1], &JSON.decode!/1)
    assert {:ok, %{kind: "notice", from: "framework"}} = Mailbox.answer_to(ctx.mailbox, u)
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}", "message #{r}"]
  end

  describe "a busy store (F-469)" do
    # Another connection holds the file's write lock past `Store.busy_bound/0`: a cue's settle is
    # skipped and counted, the part lives on, and the next cue settles the row.
    test "a cue is skipped, a start answers store_busy, and the next cue settles", ctx do
      delegates = ctx.delegates
      # Its start's settle and the seat pass the start casts run after init answers. A hold
      # then would count a skip of the start's settle, and the pass, which meets no write,
      # would end that streak before the cues. The pass is cast while this read may be queued
      # already, so a second read follows it.
      :sys.get_state(delegates, scaled(10_000))
      :sys.get_state(delegates, scaled(10_000))

      lost =
        Table.starting(ctx.dtable, %{
          host: "test",
          branch: "unit/lost",
          name: "app-unit-lost",
          model: "opus",
          brief_uuid: "x",
          deadline: Agent.get(ctx.clock, & &1)
        })

      # The start's settle and its seat pass end first (F-739: they run after the start), so
      # only the cues below meet the held lock.
      _ = :sys.get_state(delegates, scaled(10_000))
      {:ok, held} = await(fn -> Store.hold(Path.join(ctx.dir, "caf.db")) end)

      skips =
        skips_of(delegates, "Delegates", fn ->
          Delegates.cue(delegates, %{topic: "sessions:test", ids: []})
          Delegates.cue(delegates, %{topic: "sessions:test", ids: []})
          assert %{busy: %{skipped: n, streak: n}} = :sys.get_state(delegates, scaled(10_000))
          assert n >= 1
        end)

      assert skips == 1
      assert %{status: "starting"} = Table.get(ctx.dtable, lost)
      assert start(ctx, "app", "unit/one") == {:unknown, :store_busy}

      :ok = Store.let_go(held)
      Delegates.cue(delegates, %{topic: "sessions:test", ids: []})
      assert {:ok, %{reason: "interrupted"}} = row_when(ctx, lost, &(&1.status == "refused"))
      assert %{busy: %{streak: 0}} = state_of(delegates)
      assert Process.alive?(delegates)
    end

    # F-940: what the start writes of its own, met by a held store: an earlier build's table to
    # rebuild, and the claims of its last life to cut.
    for owed <- [:table, :claim] do
      test "a start that owes its #{owed} to a held store stays up, and does it after", ctx do
        %{pid: pid} = acts = acts(ctx)
        assert {:ok, %{id: id}} = start(ctx, "app", "unit/one")
        GenServer.stop(current(ctx))
        {:ok, claim} = Acts.claim(pid, "delegates:test", "app-unit-one", 1, :resume)

        if unquote(owed) == :table do
          for column <- ["parent", "project"],
              do: Store.query(ctx.dtable, "ALTER TABLE delegates ADD COLUMN #{column} TEXT", [])
        end

        file = if unquote(owed) == :table, do: "caf.db", else: "acts.db"
        {:ok, held} = await(fn -> Store.hold(Path.join(ctx.dir, file)) end)
        wait = [timeout: scaled(20_000)]

        {delegates, log} =
          own_log(fn ->
            delegates = restart(ctx, acts: pid, again_after: 50)
            ref = Process.monitor(delegates)
            Delegates.cue(delegates, %{topic: "sessions:test", ids: []})

            # Its row is there, and no answer says that it is not.
            again = ["main", "app", "unit/one", "opus", "Again.", wait]

            assert {:unknown, :store_busy} =
                     apply(Delegates, :start_delegate, [delegates | again])

            assert {:unknown, :store_busy} =
                     Delegates.fix_state(delegates, "main", "app-unit-one")

            # A second timer comes only after a second try met the held store.
            :erlang.trace(delegates, true, [:receive])

            for _ <- 1..2,
                do: assert_receive({:trace, ^delegates, :receive, :get_ready}, scaled(20_000))

            :erlang.trace(delegates, false, [:receive])
            :ok = Store.let_go(held)

            state = fn -> Delegates.fix_state(delegates, "main", "app-unit-one") end
            assert {:ok, _} = await(state, scaled(20_000))
            refute_received {:DOWN, ^ref, _, _, _}
            delegates
          end)

        said = String.split(own(log, delegates), "\n")
        assert [line] = Enum.filter(said, &(&1 =~ "its start is not done"))
        assert line =~ ":store_busy"
        assert Table.old_tree(ctx.dtable) == []
        assert %{name: "app-unit-one"} = Table.get(ctx.dtable, id)
        assert %{status: "interrupted"} = Enum.find(own_acts(acts), &(&1.id == claim))
      end
    end
  end

  test "a kill after the last reply is a finish, read from the transcript", ctx do
    # TranscriptRead: no result in the log, and the transcript ends with the reply.
    hold(ctx)
    assert {:ok, %{id: id, brief_uuid: u}} = start(ctx, "app", "unit/one")
    %{transcript: path} = stream_row(ctx, id, &(&1.messages[u].state == :delivered))

    reply = %{
      "type" => "assistant",
      "uuid" => "a1",
      "message" => %{
        "id" => "m1",
        "stop_reason" => "end_turn",
        "content" => [%{"type" => "text", "text" => "all done"}]
      }
    }

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(reply) <> "\n")
    kill_delegate(ctx, id, [])

    # Sessions' row still runs: a finish does not wait for it. The report was read from the
    # transcript, its result never written (F-202).
    assert {:ok, %{report: "taken", text: "all done", resumes: 0, taken_by: "transcript"}} =
             cue_until(ctx, id, &(&1.status == "finished"))

    assert {:ok, %{kind: "reply", from: "app-unit-one"}} = Mailbox.answer_to(ctx.mailbox, u)
  end

  test "after a restart, a starting row is settled by Sessions' row of its call", ctx do
    # Settled: running once Sessions' start, which ran on, is; the brief goes in once.
    task = Task.async(fn -> start(ctx, "slow", "unit/slow") end)

    {:ok, %{id: id}} =
      await(fn -> List.first(Table.with_status(ctx.dtable, "test", ~w(starting))) |> ok() end)

    {:ok, _} = await(fn -> ok(session_row(ctx, "slow-unit-slow")) end)

    Process.exit(ctx.delegates, :kill)
    assert {:unknown, {:exit, :killed}} = Task.await(task, scaled(5_000))
    delegates = restart(ctx)
    assert %{status: "starting"} = Table.get(ctx.dtable, id)

    write_pipe!(ctx.fifo, "go\n")

    {:ok, _} =
      await(
        fn -> if session_row(ctx, "slow-unit-slow").status == "running", do: {:ok, 1} end,
        scaled(10_000)
      )

    Delegates.cue(delegates, %{topic: "sessions:test", ids: []})
    assert {:ok, %{brief_uuid: u}} = cue_until(ctx, id, &(&1.status == "finished"))
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}"]

    # Settled with no Sessions row of its call: past its deadline it never reached Sessions.
    lost =
      Table.starting(ctx.dtable, %{
        host: "test",
        branch: "unit/lost",
        name: "app-unit-lost",
        model: "opus",
        brief_uuid: "x",
        deadline: Agent.get(ctx.clock, & &1)
      })

    restart(ctx)
    assert {:ok, %{reason: "interrupted"}} = row_when(ctx, lost, &(&1.status == "refused"))
  end

  # Delegate.tla's CutSettled (F-593): the earlier tree's Sessions, a stand-in that never takes
  # the call, ends with its mailbox, and the new tree's start id frees the name at once.
  test "a start a restart of the whole tree cut before Sessions settles at once", ctx do
    earlier = spawn(fn -> receive do: (:end -> :ok) end)
    first = restart(ctx, sessions: earlier, start_id: "first")
    cut = Task.async(fn -> start(%{ctx | delegates: first}, "app", "unit/one") end)
    assert {:ok, _} = await(fn -> queued(earlier) end)
    [%{id: id, status: "starting", start_id: "first"}] = Table.latest(ctx.dtable, "test")

    # The whole tree ends: Delegates, the Sessions it called, and Mailbox, whose mark of the
    # brief for that start is now out of hand.
    Process.exit(current(ctx), :kill)
    assert {:unknown, {:exit, :killed}} = Task.await(cut, scaled(5_000))
    Process.exit(earlier, :kill)
    :ok = stop_supervised(:mailbox)
    Process.put(:mailbox, start_mailbox(ctx))

    # The restart's first settle is done once the process answers a call; no clock moved.
    state_of(restart(ctx, start_id: "second"))
    assert %{status: "refused", reason: "interrupted", brief_uuid: u} = Table.get(ctx.dtable, id)
    assert session_row(ctx, "app-unit-one") == nil
    assert [%{status: "ended"}] = Enum.filter(rows(ctx), &(&1.uuid == u))

    assert {:ok, %{id: again, name: "app-unit-one"}} = start(ctx, "app", "unit/one")
    assert %{start_id: "second"} = Table.get(ctx.dtable, again)
  end

  # Delegate.tla's Settled: a start whose agent row Sessions wrote keeps its hold across a new
  # start id. A second start answers that row, with its deadline, as the earlier start (F-646):
  # the agent row of its call names its parent.
  test "a start that reached Sessions keeps its hold across a restart of the tree", ctx do
    first = restart(ctx, start_id: "first")
    task = Task.async(fn -> start(%{ctx | delegates: first}, "slow", "unit/slow") end)

    {:ok, %{id: id, deadline: deadline}} =
      await(fn -> List.first(Table.with_status(ctx.dtable, "test", ~w(starting))) |> ok() end)

    {:ok, _} = await(fn -> ok(session_row(ctx, "slow-unit-slow")) end)
    Process.exit(current(ctx), :kill)
    assert {:unknown, {:exit, :killed}} = Task.await(task, scaled(5_000))

    delegates = restart(ctx, start_id: "second")
    state_of(delegates)
    assert %{status: "starting"} = Table.get(ctx.dtable, id)

    assert {:ok, %{id: ^id, starting: ^deadline, again: true}} = start(ctx, "slow", "unit/slow")
    assert [_one] = Table.rows(ctx.dtable, "test")

    write_pipe!(ctx.fifo, "go\n")

    {:ok, _} =
      await(
        fn -> if session_row(ctx, "slow-unit-slow").status == "running", do: {:ok, 1} end,
        scaled(10_000)
      )

    Delegates.cue(delegates, %{topic: "sessions:test", ids: []})
    assert {:ok, _} = cue_until(ctx, id, &(&1.status == "finished"))
  end

  # F-593: with the same start id, or none, a request may still wait in Sessions' live mailbox,
  # so the row keeps its deadline; the refusal names it, and past it the row settles.
  test "a restart that cannot show a start never reached Sessions keeps its deadline", ctx do
    deadline = Agent.get(ctx.clock, & &1) + 600_000
    row = %{host: "test", model: "opus", brief_uuid: "x", deadline: deadline}

    same =
      Table.starting(ctx.dtable, Map.merge(row, %{branch: "unit/same", name: "app-unit-same"}))

    :ok = Table.update(ctx.dtable, same, start_id: "first")

    none =
      Table.starting(ctx.dtable, Map.merge(row, %{branch: "unit/none", name: "app-unit-none"}))

    state_of(restart(ctx, start_id: "first"))
    assert %{status: "starting"} = Table.get(ctx.dtable, same)
    assert %{status: "starting"} = Table.get(ctx.dtable, none)
    assert start(ctx, "app", "unit/same") == {:refused, {:starting, "app-unit-same", deadline}}

    tick(ctx, 600_000)
    cue(ctx, current(ctx))
    assert %{status: "refused", reason: "interrupted"} = Table.get(ctx.dtable, same)
    assert %{status: "refused", reason: "interrupted"} = Table.get(ctx.dtable, none)
  end

  # Delivery.tla's call transport, as run_delegate takes a report: Told; past its deadline the
  # report stays due for its parent's other transport.
  test "a report a waiting call takes is delivered by its word; past its deadline it stays due",
       ctx do
    hold(ctx)
    assert {:ok, %{id: id, brief_uuid: u}} = start(ctx, "app", "unit/one")
    assert {:unknown, :timeout} = Mailbox.await(ctx.mailbox, "main", u, 200)

    # The wait passed while the turn ran: the report is due, taken by no call.
    allow(ctx, id, u)
    File.rm!(Path.join(ctx.dir, "hold"))
    {:ok, %{report: "taken"}} = cue_until(ctx, id, &(&1.status == "finished"))
    assert {:ok, %{status: "queued", kind: "reply"}} = Mailbox.answer_to(ctx.mailbox, u)

    # A second delegate's report, taken by the call that waits on it.
    # The project's cap is one: the first agent is set apart so a second may start.
    %{id: first} = session_row(ctx, Table.get(ctx.dtable, id).name)
    CodingAgentFramework.Sessions.Table.update(ctx.table, first, status: "ended")
    assert {:ok, %{id: two, brief_uuid: u2}} = start(ctx, "app", "unit/two")
    wait = caller(ctx, u2, 10_000)
    {:ok, _} = cue_until(ctx, two, &(&1.report == "taken"))
    assert_receive {:took, {:ok, %{kind: "reply", text: "done " <> ^u2}}}, scaled(10_000)
    assert {:ok, %{status: "sending", via: "call"}} = Mailbox.answer_to(ctx.mailbox, u2)

    # The answer reached the agent: delivered, though its caller then ends.
    assert {:ok, :delivered} = settle(wait, :written)
    assert {:ok, %{status: "delivered"}} = Mailbox.answer_to(ctx.mailbox, u2)
    assert {:ok, %{status: "queued"}} = Mailbox.answer_to(ctx.mailbox, u)
  end

  # F-516, `StopClaim.tla`'s ForcedStops and ReportKept: a report Mailbox `kept` (as a row to
  # the operator is) never reads delivered, so a stop that is not forced is refused for ever.
  # The operator's forced stop ends the delegate, and its report row stays as it was.
  test "the operator's forced stop ends a delegate whose report was kept", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    {:ok, %{id: reply}} = Mailbox.answer_to(ctx.mailbox, u)
    Mailbox.Table.update(ctx.mtable, reply, status: "kept")
    stream_row(ctx, id, & &1.idle)

    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert :ok = Delegates.fix_check(:end, state)

    assert {:refused, {:report, "kept"}} =
             Delegates.fix(current(ctx), "main", name, :end, state)

    assert {:ok, :stopped} = Delegates.fix(current(ctx), "main", name, {:end, :force}, state)
    assert %{status: "finished", report: "taken"} = Table.get(ctx.dtable, id)
    assert {:ok, %{id: ^reply, status: "kept"}} = Mailbox.answer_to(ctx.mailbox, u)
    {:ok, _} = await(fn -> if Agents.free?(session_row(ctx, name)), do: {:ok, 1} end)
  end

  test "a delegate stopped after its report is ended, and no longer holds its parent's cap",
       ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    wait = caller(ctx, u, 10_000)
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    assert_receive {:took, {:ok, _}}, scaled(10_000)

    # Not yet delivered to its parent: a stop is refused, and the row stays finished.
    assert {:ok, state} = Delegates.fix_state(current(ctx), "main", name)

    assert {:refused, {:report, "sending"}} =
             Delegates.fix(current(ctx), "main", name, :end, state)

    assert {:ok, :delivered} = settle(wait, :written)

    # A row to it still open refuses the stop too: it would be cut. The word goes in while a
    # turn the parent's message started waits on a permission, so the row stays due.
    hold(ctx)
    {:ok, {:queued, busy}} = Mailbox.message(ctx.mailbox, "main", name, "Busy.")
    {:ok, %{uuid: b}} = mailbox_until(ctx, busy, &(&1.status == "delivered"))
    stream_row(ctx, id, &(&1.requests["req-" <> b] != nil))
    {:ok, {:queued, open}} = Mailbox.go_on(ctx.mailbox, name, "Later.", Stream.uuid())
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)

    assert {:refused, {:open, [^open]}} =
             Delegates.fix(current(ctx), "main", name, :end, state)

    File.rm!(Path.join(ctx.dir, "hold"))
    allow(ctx, id, b)
    {:ok, _} = mailbox_until(ctx, open, &(&1.status == "delivered"))
    stream_row(ctx, id, & &1.idle)

    # Stopped: the process is gone, and the agent row is `ended` without a cue from the test, as
    # the stop's own end brings it. It keeps its place in the tree, and its cap is free.
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert {:ok, :stopped} = Delegates.fix(current(ctx), "main", name, :end, state)

    {:ok, %{status: "ended"}} =
      await(fn ->
        case session_row(ctx, name) do
          %{status: "ended"} = row -> {:ok, row}
          _ -> :none
        end
      end)

    assert %{status: "finished", report: "taken"} = Table.get(ctx.dtable, id)
    assert Agents.children(ctx.agents, "main") == 0
    assert {:ok, %{id: two}} = start(ctx, "app", "unit/two")
    assert two != id

    # A later cue does not move an ended agent. A stop after it ended answers that it is already
    # stopped, and writes nothing (F-461).
    cue(ctx, current(ctx))
    assert %{status: "ended"} = agent = session_row(ctx, name)
    row = Table.get(ctx.dtable, id)
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert {:ok, :already_stopped} = Delegates.fix(current(ctx), "main", name, :end, state)
    assert {session_row(ctx, name), Table.get(ctx.dtable, id)} == {agent, row}
  end

  # F-461: a stop is idempotent. A second stop, made before the first stop's own cue ends the
  # agent row, answers ok as the first did, and ends nothing a second time.
  test "a second stop answers already stopped, and ends nothing twice", ctx do
    {id, name} = delivered(ctx)
    stream_row(ctx, id, & &1.idle)
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert {:ok, :stopped} = Delegates.fix(current(ctx), "main", name, :end, state)

    {:ok, again} = Delegates.fix_state(current(ctx), "main", name)
    assert {:ok, :already_stopped} = Delegates.fix_check(:end, again)
    assert {:ok, :already_stopped} = Delegates.fix(current(ctx), "main", name, :end, again)
    assert %{status: "finished", report: "taken"} = Table.get(ctx.dtable, id)
    ended(ctx, name)
    assert Enum.count(HeadlessStandIn.taken(ctx.dir), &(&1 == "end")) == 1
  end

  # F-461: a finished delegate whose process exited, before Sessions has settled its agent row
  # (still `running`), was refused `:gone`, though nothing of it was left to stop. The
  # rows and Stream's exit say it ended: the stop answers ok at once, and writes nothing.
  test "a stop of a finished delegate whose process is gone answers already stopped", ctx do
    {id, name} = delivered(ctx)
    stream_row(ctx, id, & &1.idle)
    kill_delegate(ctx, id, [])
    assert %{status: "running"} = agent = session_row(ctx, name)
    row = Table.get(ctx.dtable, id)

    assert {:ok, %{status: "finished", gone: true, ended: false} = state} =
             Delegates.fix_state(current(ctx), "main", name)

    assert {:ok, :already_stopped} = Delegates.fix(current(ctx), "main", name, :end, state)
    assert {session_row(ctx, name), Table.get(ctx.dtable, id)} == {agent, row}
    refute "end" in HeadlessStandIn.taken(ctx.dir)
  end

  # F-461: a `failed` row whose agent row ended is already stopped, as a `finished` one is.
  test "a stop of a failed delegate whose agent row ended answers already stopped", ctx do
    {id, name} = stopped_and_ended(ctx)
    :ok = Table.update(ctx.dtable, id, status: "failed")
    {agent, row} = {session_row(ctx, name), Table.get(ctx.dtable, id)}

    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert {:ok, :already_stopped} = Delegates.fix(current(ctx), "main", name, :end, state)
    assert {session_row(ctx, name), Table.get(ctx.dtable, id)} == {agent, row}
  end

  # F-461, Move.tla's Copied and Resuming: while a move copies, its agent row is free and its
  # process gone, and the move then starts the process again. A stop then is refused `{:moving,
  # phase}`, not answered already stopped; once no move is under way, it is.
  test "a stop while a move of its agent copies is refused moving, and stops nothing", ctx do
    {id, name} = stopped_and_ended(ctx)
    agent_id = session_row(ctx, name).id
    :ok = Sessions.Table.update(ctx.table, agent_id, status: "stopped", move: "copying")
    {agent, row} = {session_row(ctx, name), Table.get(ctx.dtable, id)}

    assert {:ok, %{moving: "copying", ended: true} = state} =
             Delegates.fix_state(current(ctx), "main", name)

    assert {:refused, {:moving, "copying"}} = Delegates.fix_check(:end, state)
    assert {:refused, {:moving, "copying"}} = Delegates.fix_check({:end, :force}, state)

    assert {:refused, {:moving, "copying"}} =
             Delegates.fix(current(ctx), "main", name, :end, state)

    assert {session_row(ctx, name), Table.get(ctx.dtable, id)} == {agent, row}

    :ok = Sessions.Table.update(ctx.table, agent_id, status: "ended", move: nil)
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert {:ok, :already_stopped} = Delegates.fix(current(ctx), "main", name, :end, state)
  end

  # F-580 (`DelegateClaim.tla`'s MoveAlone and MoveFreesKey; Break MoveOwnKey, MoveKeepsKey): a
  # move of a delegate claims the key its fixes claim, the state `fix_state/3` reads, and holds
  # it until its act ends. A stop meanwhile is refused with the move's actor, and stops nothing.
  # Once the act ended, unknown, moved or refused before it began, the state names that move, so
  # the next claim of it is taken: the next move's, then the parent's end, which stops it.
  test "a stop while a move of its delegate runs is refused claimed; each end frees it", ctx do
    acts = with_acts(ctx)
    {_id, name} = delivered(ctx)
    delegates = current(ctx)

    by = %{
      state: fn -> Delegates.fix_state(delegates, "main", name) end,
      check: &Delegates.fix_check(:end, &1),
      fix: &Delegates.fix(delegates, "main", name, :end, &1)
    }

    # Unknown, then moved: each move's act claimed and settled as `Mover` claims and settles it.
    first =
      for answer <- [{:unknown, :stand_in}, {:ok, "side"}], reduce: nil do
        last ->
          assert {:ok, %{moved: ^last} = state} = Delegates.fix_state(current(ctx), "main", name)
          {:ok, act} = Acts.claim(acts.pid, "operator", name, state, :move)
          {:ok, :acted} = Acts.acted(acts.pid, act)
          assert {:refused, {:claimed, "operator"}} = Acts.fix(acts.pid, "main", name, "end", by)
          {:ok, _} = Acts.answered(acts.pid, act, answer)
          act
      end

    # A real move, held at its pick: the stop is refused, the delegate's process runs on.
    test = self()

    usable = fn account ->
      send(test, {:usable_held, self()})
      assert_receive :usable_go, scaled(60_000)
      {:refused, {:not_logged_in, account}}
    end

    two = two(ctx)
    {:ok, _} = Accounts.prepare(two, "side", %{})

    mover_opts = [
      host: "test",
      sessions: ctx.sessions,
      sessions_db: Path.join(ctx.dir, "caf.db"),
      mailbox: mailbox(ctx),
      accounts: two,
      usage: nil,
      acts: acts.pid,
      launch: fn _row, _opts -> {:refused, :not_reached} end,
      usable: usable
    ]

    mover = start_supervised!({Mover, mover_opts})
    {:ok, %{moved: ^first} = key} = Delegates.fix_state(current(ctx), "main", name)
    %{pid: pid} = session_row(ctx, name)
    assert {:ok, %{act: act}} = Mover.move(mover, "operator", name, to: "side", key: key)
    assert_receive {:usable_held, pick}, scaled(10_000)

    claimed = {:refused, {:claimed, "operator"}}
    assert Delegates.fix_state(current(ctx), "main", name) == claimed
    assert Acts.fix(acts.pid, "main", name, "end", by) == claimed
    assert Acts.claim(acts.pid, "main", name, key, :end) == claimed
    assert Delegates.fix(current(ctx), "main", name, :end, key) == claimed
    assert %{status: "running", pid: ^pid} = session_row(ctx, name)

    # Refused before it began: the act failed, and the parent's end stops the delegate.
    send(pick, :usable_go)

    assert {:ok, %{outcome: "failed"}} =
             await(fn ->
               case Acts.get(acts.pid, act) do
                 {:ok, %{status: "settled"}} = settled -> settled
                 open -> {:open, open}
               end
             end)

    assert {:ok, %{moved: ^act}} = Delegates.fix_state(current(ctx), "main", name)
    assert {:ok, %{done: :stopped}} = Acts.fix(acts.pid, "main", name, "end", by)
  end

  # F-461: a free agent row that holds a usage limit may still begin a move, which resumes it
  # (`Sessions.begin_move/4`, Move.tla's LimitMove). So its stop is not answered already
  # stopped: it goes on as before F-461, refused with the agent row's status.
  test "a stop of a finished delegate whose free agent row holds a limit is not ok", ctx do
    {id, name} = stopped_and_ended(ctx)
    limit = ~s({"until":#{System.os_time(:second) + 3600},"step":"look"})
    :ok = Sessions.Table.update(ctx.table, session_row(ctx, name).id, usage_limit: limit)

    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert %{limited: true, ended: true} = state
    assert :ok = Delegates.fix_check(:end, state)

    assert {:refused, {:status, "ended"}} =
             Delegates.fix(current(ctx), "main", name, :end, state)

    assert %{status: "finished"} = Table.get(ctx.dtable, id)
  end

  # F-461 (its new-1): a finished delegate whose agent row is `stopping`, between its process's
  # end and Sessions' settle, answers `{:unknown, {:not_settled, "stopping"}}` at once, and asks
  # nothing of Sessions. The stand-in holds the first stop where Sessions would mark the row.
  test "a stop of a finished delegate whose agent row is stopping answers not settled", ctx do
    standin = start_supervised!({__MODULE__.HeldStop, {ctx.sessions, self()}})
    restart(ctx, sessions: standin)
    {id, name} = delivered(ctx)
    stream_row(ctx, id, & &1.idle)
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    delegates = current(ctx)
    first = Task.async(fn -> Delegates.fix(delegates, "main", name, :end, state) end)
    assert_receive {:stop_held, ^name}, scaled(10_000)

    :ok = Table.update(ctx.dtable, id, status: "finished")
    :ok = Sessions.Table.update(ctx.table, session_row(ctx, name).id, status: "stopping")
    {:ok, again} = Delegates.fix_state(current(ctx), "main", name)
    assert %{status: "finished", ended: false, gone: false} = again

    assert {:unknown, {:not_settled, "stopping"}} =
             Delegates.fix(current(ctx), "main", name, :end, again)

    :ok = __MODULE__.HeldStop.unknown(standin)
    assert {:unknown, :stand_in} = Task.await(first, scaled(10_000))
  end

  # F-1016: `Sessions` keeps such a row `stopping` until the delegate's scope is empty.
  test "a delegate whose stop is left holds its place, and its parent's end is told by no notice",
       ctx do
    standin = start_supervised!({__MODULE__.HeldStop, {ctx.sessions, self()}})
    restart(ctx, sessions: standin)
    {id, name} = delivered(ctx)
    stream_row(ctx, id, & &1.idle)
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    delegates = current(ctx)
    stop = Task.async(fn -> Delegates.fix(delegates, "main", name, :end, state) end)
    assert_receive {:stop_held, ^name}, scaled(10_000)
    told = rows(ctx)
    session = session_row(ctx, name).id
    :ok = Sessions.Table.update(ctx.table, session, status: "stopping", reason: "left")
    :ok = __MODULE__.HeldStop.unknown(standin)
    assert {:unknown, _} = Task.await(stop, scaled(10_000))
    cue(ctx, current(ctx))
    assert %{status: "stopping"} = session_row(ctx, name)

    # Its report was taken, so it holds no place. One with no report does.
    :ok = Table.update(ctx.dtable, id, report: "none")
    full = {:refused, {:cap, 1, [%{name: name, why: :active}]}}
    assert start(ctx, "app", "unit/two") == full
    :ok = Table.update(ctx.dtable, id, report: "taken")

    :ok = Sessions.Table.update(ctx.table, session, status: "stopped", reason: nil)
    cue(ctx, current(ctx))
    ended(ctx, name)
    assert rows(ctx) == told
  end

  # F-437, Delegate.tla's BoundPasses437 and DelegateEnds: FinishedEnds, with no stop called.
  # The end is a stop's: its claim in Acts, then Sessions' stop, and the agent row `ended`.
  test "a delegate whose report was taken ends by itself past its bound, with no stop", ctx do
    acts = with_acts(ctx)
    {id, name} = delivered(ctx)
    since = quiet_seen(ctx, id)

    # Its report was taken: it holds no slot of its parent's cap of one, before its end too.
    hold(ctx)
    assert {:ok, %{id: two}} = start(ctx, "app", "unit/two")
    assert two != id

    # Short of the bound nothing happens; past it, it ends.
    tick(ctx, 600_000 - 1)
    cue(ctx, current(ctx))
    assert %{status: "running"} = session_row(ctx, name)
    assert state_of(current(ctx)).quiet[id].since == since
    tick(ctx, 1)
    cue(ctx, current(ctx))
    ended(ctx, name)

    assert %{status: "finished", report: "taken"} = Table.get(ctx.dtable, id)
    # Its claim is on the state a parent's fix claims (F-569).
    assert [%{act: "end", target: ^name, state: state}] = ends(acts)
    assert %{"id" => ^id, "status" => "finished", "report" => "taken"} = JSON.decode!(state)
  end

  # F-965, `Carried.tla`: the delegate told its parent in its brief's turn what its report says. That
  # message is given up on, and the report goes in its place: it is delivered, and the delegate ends.
  test "a delegate whose report a lost message carried has it delivered, and ends by itself",
       ctx do
    _acts = with_acts(ctx)
    hold(ctx)
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &is_map_key(&1.requests, "req-#{u}"))
    text = "done #{u}"
    {:ok, {:queued, said}} = Mailbox.message(mailbox(ctx), name, "main", text)
    File.rm!(Path.join(ctx.dir, "hold"))
    allow(ctx, id, u)
    assert {:ok, %{status: "finished"}} = cue_until(ctx, id, &(&1.report == "taken"))
    assert %{status: "carried", replaced_by: ^said, id: report} = answer(ctx, u)

    # Its deliver bound passes: no process of `main` runs here.
    :ok = Mailbox.Table.update(ctx.mtable, said, created_at: 0)
    cued(mailbox(ctx), %{topic: "sessions:test", ids: []})
    assert %{status: "undelivered"} = Mailbox.Table.get(ctx.mtable, said)
    wait = caller(ctx, u, scaled(10_000))
    assert_receive {:took, {:ok, %{id: ^report, text: ^text}}}, scaled(10_000)
    assert {:ok, :delivered} = settle(wait, :written)
    mailbox_cued(ctx)

    quiet_seen(ctx, id)
    tick(ctx, 600_000)
    cue(ctx, current(ctx))
    ended(ctx, name)
  end

  # F-860b, `OneWake.tla`: a finished quiet delegate is a row the settle walks again, so its
  # bound is kept under the one wake. Past it, the timer alone brings the settle that ends it.
  test "a finished quiet delegate ends at its bound by the one wake, with no cue", ctx do
    _acts = with_acts(ctx)
    {id, name} = delivered(ctx)
    since = quiet_seen(ctx, id)

    # 1 s short of the bound on the app's clock: the settle arms the wake at the bound.
    tick(ctx, 600_000 - 1_000)
    cue(ctx, current(ctx))
    assert %{wake: %{at: at}} = state_of(current(ctx))
    assert at <= since + 600_000
    tick(ctx, 1_000)
    ended(ctx, name)
  end

  # F-860b: a row with a call under way has no time in the one wake, and its answer comes on no
  # topic this part reads. A seat's answer for a finished quiet delegate keeps `again_at`, so
  # the next settle walks the row and keeps its quiet end again, with no cue after the answer.
  # The ask is put under way by hand, as a seat pass puts one, and the test plays the
  # Scheduler's grant: a real ask comes only with a row open to the delegate, which is then
  # not quiet.
  test "a quiet delegate's seat answered with no cue after it keeps a wake at its end", ctx do
    {id, name} = delivered(ctx)
    since = quiet_seen(ctx, id)
    ask = %{id: id, seat: 1, parent: nil, name: name}
    :sys.replace_state(current(ctx), &put_in(&1.pending["seat-test"], ask), scaled(5_000))

    # A settle while the ask is under way leaves the row out: nothing else keeps a time.
    cue(ctx, current(ctx))
    assert %{wake: nil, quiet: %{^id => %{since: ^since}}} = state_of(current(ctx))

    send(current(ctx), {:lease, "seat-test", {:ok, %{}}})
    assert %{again_at: again, wake: %{ref: ref}} = state_of(current(ctx))
    assert is_integer(again) and is_integer(Process.read_timer(ref))

    # The wake's settle walks the row and keeps its quiet end; no cue comes from here.
    {:ok, wake} =
      await(fn ->
        case state_of(current(ctx)) do
          %{again_at: nil, wake: %{at: at} = wake} when at == since + 600_000 -> {:ok, wake}
          other -> {:not_yet, other.wake}
        end
      end)

    assert is_integer(Process.read_timer(wake.ref))
  end

  # F-860b: with no row that may move and nothing owed, a settle keeps no time and arms no wake.
  test "a settle with no open rows arms no wake", ctx do
    cue(ctx, current(ctx))
    assert %{wake: nil, again_at: nil} = state_of(current(ctx))
  end

  # F-842: an own end's claim has what its step's reads left, with a deadline on the clock Acts
  # reads. Here a stand-in for `Acts` holds the claim of the end, and only that: the step's
  # reads of `Acts` are answered. The step's claim runs out, and Delegates is held. The clock
  # moves past the claim's deadline, and the claim then reaches `Acts`, late: it is refused and
  # writes nothing. Without the deadline, it would be taken and left `claimed`, with no one to
  # settle it. After Delegates resumes, a later settle may end the delegate by its own end,
  # which is no fault. It ends, by its own end or its parent's, and no claim is left open.
  test "an own end's claim Acts reads past the step's bound leaves no claim behind", ctx do
    acts = acts(ctx)
    standin = start_supervised!({__MODULE__.HeldClaim, {acts.pid, self()}})
    # The step reads the session's log first, and that read keeps 1,500 ms of its bound for a
    # shell that must be killed (`Shell.bound/1`): a bound under it leaves the shell 1 ms. What
    # is above it is scaled: a step whose reads leave under 500 ms makes no claim at all.
    budget = 2_000 + scaled(1_000)
    restart(ctx, acts: standin, row_budget: budget)
    {id, name} = delivered(ctx)
    quiet_seen(ctx, id)
    delegates = current(ctx)

    tick(ctx, 600_000)
    # A step whose reads ran out makes no claim, so the next cue tries again. Each round waits a
    # step's bound, so few cues wait ahead of the suspend.
    {:ok, deadline} =
      await(
        fn ->
          {:ok, _} = Stream.read(ctx.stream)
          cued(mailbox(ctx), %{topic: "stream:test", ids: []})
          Delegates.cue(delegates, %{topic: "stream:test", ids: []})

          receive do
            {:holding_claim, deadline} -> {:ok, deadline}
          after
            budget -> :not_yet
          end
        end,
        scaled(30_000)
      )

    # Held once the step whose claim ran out has ended. A claim of a later settle is held too.
    :ok = :sys.suspend(delegates, scaled(10_000))
    on_exit(fn -> if Process.alive?(delegates), do: :sys.resume(delegates) end)
    tick(ctx, 2 * budget)
    assert ctx.dopts[:clock].() >= deadline
    answers = __MODULE__.HeldClaim.release(standin)
    assert answers != [] and Enum.all?(answers, &(&1 == {:refused, :caller_gone}))
    assert ends(acts) == []
    :ok = :sys.resume(delegates)

    # Its end: the parent's, or its own if a later settle took it first, which refuses the
    # parent's. A parent's end not answered in time is sent again.
    {:ok, _} =
      await(
        fn ->
          case session_row(ctx, name) do
            %{status: "ended"} = row ->
              {:ok, row}

            row ->
              with {:ok, state} <- Delegates.fix_state(delegates, "main", name),
                   do: Delegates.fix(delegates, "main", name, :end, state)

              {:not_yet, row}
          end
        end,
        scaled(60_000)
      )

    {:ok, _} =
      await(fn ->
        open = for %{status: s} = row <- ends(acts), s in ~w(claimed acted), do: row
        if open == [], do: {:ok, :none_open}, else: {:not_yet, open}
      end)
  end

  # F-877: `Stream`'s own read may show the turn's end before `Mailbox` has settled the message, so
  # a settle between the two reads the row busy. No sign of the row moves after that: only the
  # cue `Mailbox`'s write brings has it walked again. `Mailbox` reads the replay only once the
  # test lets it, so `Delegates` always settles first (F-919).
  @tag :late_replays
  test "a turn read as ended before its message is settled is read quiet at Mailbox's cue", ctx do
    {id, name} = delivered(ctx)
    first = quiet_seen(ctx, id)
    tick(ctx, 300_000)

    :ok = __MODULE__.LateReplays.hold(ctx.mopts[:stream])
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", name, "One more.")
    %{uuid: mu} = Mailbox.Table.get(ctx.mtable, m)
    stream_row(ctx, id, &(&1.idle and match?(%{state: :delivered}, &1.messages[mu])))

    # Delegates alone is cued, twice: the second finds nothing moved.
    for _ <- 1..2, do: Delegates.cue(current(ctx), %{topic: "stream:test", ids: []})
    assert state_of(current(ctx)).quiet[id] == nil
    assert Mailbox.Table.get(ctx.mtable, m).status == "sending"

    :ok = __MODULE__.LateReplays.let_go(ctx.mopts[:stream])
    {:ok, _} = mailbox_until(ctx, m, &(&1.status == "delivered"))
    assert cue(ctx, current(ctx)).quiet[id] == nil
    mailbox_cued(ctx)
    assert %{since: since} = state_of(current(ctx)).quiet[id]
    assert since > first
  end

  # F-437: a message before the bound goes in as before, and its turn starts the bound again.
  test "a message to a quiet finished delegate before its bound goes in, and it is not ended",
       ctx do
    {id, name} = delivered(ctx)
    first = quiet_seen(ctx, id)
    tick(ctx, 300_000)

    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", name, "One more.")
    {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
    stream_row(ctx, id, &(&1.idle and &1.messages[mu].state == :delivered))
    assert "message #{mu}" in HeadlessStandIn.taken(ctx.dir)

    # The first read's bound has passed, not the new state's: it runs on.
    {:ok, _} = await(fn -> if quiet_seen(ctx, id) > first, do: {:ok, 1} end)
    tick(ctx, 300_000)
    cue(ctx, current(ctx))
    assert %{status: "running"} = session_row(ctx, name)

    tick(ctx, 300_000)
    cue(ctx, current(ctx))
    ended(ctx, name)
  end

  # F-891: a node reads its agents by the same rule. Its test has the same steps.
  test "a finished delegate is kept while a command of it runs, and ends by itself after that",
       ctx do
    fifo = Path.join(ctx.dir, "bg.fifo")
    {_, 0} = System.cmd(program!(:mkfifo), [fifo])
    {id, name} = delivered(ctx)
    quiet_seen(ctx, id)

    {:ok, {:queued, _}} = Mailbox.message(ctx.mailbox, "main", name, "bg go")
    stream_row(ctx, id, &(&1.idle and &1.background.tasks != []))

    for _ <- 1..3 do
      mailbox_cued(ctx)
      cue(ctx, current(ctx))
      tick(ctx, 600_000)
    end

    assert state_of(current(ctx)).quiet[id] == nil
    assert %{status: "running"} = session_row(ctx, name)

    for line <- ["end\n", "init\n", "end\n"], do: write_pipe!(fifo, line)
    stream_row(ctx, id, &(&1.idle and &1.background.changes == 2 and &1.waking == nil))
    quiet_seen(ctx, id)
    tick(ctx, 600_000)
    cue(ctx, current(ctx))
    ended(ctx, name)
  end

  # F-974, `StreamCut.tla`'s StopForced and StopEnds. The row reads a turn that runs.
  test "a delegate whose log was cut is ended by the operator's forced stop alone", ctx do
    restart(ctx, stall_bound: @subject_stall_bound)
    {id, name, pid} = retrying(ctx)
    %{offset: offset} = stream_row(ctx, id, &is_map(&1.retrying))
    cut_log(ctx, id)

    # The stall's mark has the count of cuts, so its notice is a new one.
    assert stall_mark(ctx, id) =~ ~r{\A\d+/1\z}
    tick(ctx, 60_000)
    cue(ctx, current(ctx))
    assert [%{to_agent: "main", text: text, reply_to: key}] = notices(ctx)
    assert text =~ "its event log lost its end, before byte #{offset}"
    assert text =~ "the operator's end with force: true"
    assert key =~ ~r{:\d+/1\z}
    cue(ctx, current(ctx))
    assert [_] = notices(ctx)

    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)

    # With no report a plain stop is refused before any read, as of every running delegate.
    for fix <- [:end, {:end, :unreported}] do
      assert {:refused, {:report, "none"}} =
               Delegates.fix(current(ctx), "main", name, fix, state)
    end

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert alive?(pid)

    assert {:ok, {:stopped, :log_lines_lost}} =
             Delegates.fix(current(ctx), "main", name, {:end, :force}, state)

    refute alive?(pid)

    assert %{status: "finished", report: "unreported", reason: "log_lines_lost"} =
             Table.get(ctx.dtable, id)

    # The project's cap is one.
    cue(ctx, current(ctx))
    ended(ctx, name)
    assert {:ok, _} = start(ctx, "app", "unit/two")
  end

  test "a forced stop of a delegate whose log is whole again is as any forced one", ctx do
    {id, name, pid} = retrying(ctx)
    {log, whole} = cut_log(ctx, id)
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    File.write!(log, whole)

    assert {:refused, {:not_idle, "busy"}} =
             Delegates.fix(current(ctx), "main", name, {:end, :force}, state)

    assert %{status: "running", report: "none", reason: nil} = Table.get(ctx.dtable, id)
    assert alive?(pid)
  end

  # F-1050: the request's input in its log is longer than a card shows.
  test "a headless delegate's call that no card shows whole takes a deny alone", ctx do
    hold(ctx)
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    short = "req-" <> u
    %{session: sid} = stream_row(ctx, id, &is_map_key(&1.requests, short))

    asked = %{"command" => String.duplicate("a", 70_000)}
    request = %{"subtype" => "can_use_tool", "tool_name" => "Bash", "input" => asked}
    line = %{"type" => "control_request", "request_id" => "long", "request" => request}
    log = Path.join(Stream.dir(ctx.dir, sid), "events.jsonl")
    File.write!(log, JSON.encode!(line) <> "\n", [:append])
    stream_row(ctx, id, &is_map_key(&1.requests, "long"))

    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    allow = {:answer, "long", "allow"}
    assert {:refused, {:withheld, why}} = withheld = Delegates.fix_check(allow, state)
    assert why =~ "too long"
    assert Delegates.fix(current(ctx), "main", name, allow, state) == withheld
    assert Delegates.fix_check({:answer, "long", "deny"}, state) == :ok
    assert Delegates.fix_check({:answer, short, "allow"}, state) == :ok
    deny = {:answer, "long", "deny"}
    assert {:ok, _} = Delegates.fix(current(ctx), "main", name, deny, state)
  end

  test "a quiet delegate's own end and its parent's wait while its log is cut", ctx do
    {id, name} = delivered(ctx)
    quiet_seen(ctx, id)
    %{offset: offset} = stream_row(ctx, id, & &1.idle)
    {log, whole} = cut_log(ctx, id)
    tick(ctx, 600_000)
    cue(ctx, current(ctx))
    assert %{tries: 1, stopped: false} = retried(ctx, id)
    assert %{status: "running", pid: pid} = session_row(ctx, name)

    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)

    assert Delegates.fix(current(ctx), "main", name, :end, state) ==
             {:unknown, {:log_place_gone, offset}}

    assert alive?(pid)

    File.write!(log, whole)
    tick(ctx, 60_000)
    cue(ctx, current(ctx))
    ended(ctx, name)
  end

  # F-978. Nothing says what it does, so no other fix is judged, and nothing else ends it.
  test "a delegate whose stream row can't be read is ended by the forced stop alone", ctx do
    {id, name, pid} = retrying(ctx)
    ctx = unreadable(ctx, name)
    unknown = {:unknown, {:row_unreadable, session_row(ctx, name).session_id}}
    cue(ctx, current(ctx))

    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    allow = {:answer, "r1", "allow"}

    for fix <- [:end, {:end, :unreported}, :interrupt, :resume, allow] do
      assert Delegates.fix_check(fix, state) == unknown
      assert Delegates.fix(current(ctx), "main", name, fix, state) == unknown
    end

    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    assert alive?(pid)
    assert Delegates.fix_check({:end, :force}, state) == :ok

    assert {:ok, {:stopped, :row_unreadable}} =
             Delegates.fix(current(ctx), "main", name, {:end, :force}, state)

    refute alive?(pid)

    # Its last reply can't be read either, and its parent is told so, once.
    {:ok, row} = cue_until(ctx, id, &(&1.report == "taken"))
    assert %{status: "finished", taken_by: "forced", reason: "row_unreadable"} = row
    assert row.text =~ "the operator ended it, and its last reply was not read"
    cue(ctx, current(ctx))
    assert [%{to_agent: "main"}] = Enum.filter(rows(ctx), &(&1.text == row.text))

    # Asked again, it has nothing left to stop; and the project's cap is one.
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert Delegates.fix_check(:end, state) == {:ok, :already_stopped}
    assert {:ok, _} = start(ctx, "app", "unit/two")
  end

  test "a delegate whose stream row can't be read, its process gone, is settled by that stop",
       ctx do
    {id, name, pid} = retrying(ctx)
    ctx = unreadable(ctx, name)
    kill(pid)

    {:ok, _} =
      await(fn ->
        cue(ctx, current(ctx))
        # The sampler's, once the held socket went: `Stream` says nothing of this one's end.
        :ok = Sessions.cue(ctx.sessions, %{topic: "tmux:test:caf", ids: []})
        if Agents.free?(session_row(ctx, name)), do: {:ok, 1}, else: session_row(ctx, name)
      end)

    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert {:unknown, {:row_unreadable, _}} = Delegates.fix_check(:end, state)
    assert %{status: "running"} = Table.get(ctx.dtable, id)

    assert {:ok, :already_stopped} =
             Delegates.fix(current(ctx), "main", name, {:end, :force}, state)

    assert %{status: "failed"} = Table.get(ctx.dtable, id)
  end

  # `name`'s row in `Stream` can't be read from here on, as each part finds it at its start.
  defp unreadable(ctx, name) do
    ctx = SessionsSetup.unreadable(ctx, session_row(ctx, name).session_id)
    :ok = stop_supervised(:mailbox)
    mopts = Keyword.put(ctx.mopts, :stream, ctx.stream)
    mailbox = start_supervised!(Supervisor.child_spec({Mailbox, mopts}, id: :mailbox))
    Process.put(:mailbox, mailbox)
    ctx = %{ctx | mopts: mopts, mailbox: mailbox}
    ctx = %{ctx | dopts: Keyword.put(ctx.dopts, :stream, ctx.stream)}
    restart(ctx)
    ctx
  end

  # F-437, Delegate.tla's Active: the cap counts only the delegates still at work.
  test "a parent with three finished delegates and one running starts another, under a cap of 3",
       ctx do
    projects = Keyword.fetch!(ctx.dopts, :projects)
    restart(ctx, projects: Map.update!(projects, "app", &%{&1 | cap: 3}))
    for b <- ~w(unit/a unit/b unit/c), do: delivered(ctx, b)
    # Only an interactive delegate is kept past its report, and a keep is a boolean.
    assert {:refused, {:bad, :keep}} = start_with(ctx, keep: true)
    assert {:refused, {:bad, :keep}} = start_with(ctx, keep: "yes")
    hold(ctx)
    assert {:ok, %{id: one}} = start(ctx, "app", "unit/one")
    assert {:ok, %{id: two}} = start(ctx, "app", "unit/two")
    assert one != two
    assert Agents.children(ctx.agents, "main") == 5
  end

  # F-437, Delegate.tla's Active: a finished delegate taken up again by a message counts again
  # while its turn runs, and is left out once it is quiet.
  test "a finished delegate a message takes up again holds its slot while its turn runs", ctx do
    {id, name} = delivered(ctx)
    hold(ctx)
    {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", name, "One more.")
    {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
    stream_row(ctx, id, &(&1.requests["req-" <> mu] != nil))

    assert {:refused, {:cap, 1, [%{name: ^name, why: :busy_after_report}]}} =
             start(ctx, "app", "unit/two")

    File.rm!(Path.join(ctx.dir, "hold"))
    allow(ctx, id, mu)
    stream_row(ctx, id, &(&1.idle and &1.messages[mu].state == :delivered))
    assert {:ok, %{id: two}} = start(ctx, "app", "unit/two")
    assert two != id
  end

  # F-437: an own end's stop that does not answer ok is tried again while the delegate stays
  # quiet; a parent's stop meanwhile answers that the end is under way, and stops nothing twice.
  # F-952: the next try comes at its retry time. Its own cue brought it at once before, and a
  # stop that is refused at once was then asked again without end.
  test "an own end whose stop answers unknown is tried again, and a parent's stop waits on it",
       ctx do
    standin = start_supervised!({__MODULE__.HeldStop, {ctx.sessions, self()}})
    restart(ctx, sessions: standin)
    {id, name} = delivered(ctx)
    quiet_seen(ctx, id)
    tick(ctx, 600_000)
    cue(ctx, current(ctx))
    assert_receive {:stop_held, ^name}, scaled(10_000)

    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert {:ok, :ending} = Delegates.fix(current(ctx), "main", name, :end, state)

    :ok = __MODULE__.HeldStop.unknown(standin)
    retry = noted(ctx, id)
    tick(ctx, 60_000 - 1)
    cue(ctx, current(ctx))
    assert %{tries: 1, retry: ^retry} = retried(ctx, id)
    tick(ctx, 1)
    cue(ctx, current(ctx))
    ended(ctx, name)
    assert %{tries: 2} = retried(ctx, id)
  end

  # F-569 (`DelegateClaim.tla`'s OneInFlight): the own end claims the state a parent's fix
  # claims (`fix_state/3`'s). While its stop is held, the parent's `end` through `Acts.fix/6`,
  # as MCP's tool takes it, is refused as claimed and reaches no stop.
  test "an own end and a parent's end claim one state: the second is refused while one runs",
       ctx do
    standin = start_supervised!({__MODULE__.HeldStop, {ctx.sessions, self()}})
    acts = acts(ctx)
    restart(ctx, sessions: standin, acts: acts.pid)
    {id, name} = delivered(ctx)
    quiet_seen(ctx, id)
    tick(ctx, 600_000)
    cue(ctx, current(ctx))
    assert_receive {:stop_held, ^name}, scaled(10_000)

    delegates = current(ctx)
    {:ok, state} = Delegates.fix_state(delegates, "main", name)

    by = %{
      state: fn -> Delegates.fix_state(delegates, "main", name) end,
      check: &Delegates.fix_check(:end, &1),
      fix: &Delegates.fix(delegates, "main", name, :end, &1)
    }

    assert {:refused, {:claimed, "delegates:test"}} = Acts.fix(acts.pid, "main", name, "end", by)
    assert [%{status: "claimed", state: claimed}] = ends(acts)
    assert claimed == CodingAgentFramework.Store.text(state)

    # F-952: the next try comes at its retry time, and its claim takes the first's over.
    :ok = __MODULE__.HeldStop.unknown(standin)
    noted(ctx, id)
    tick(ctx, 60_000)
    cue(ctx, current(ctx))
    ended(ctx, name)
    {:ok, _} = await(fn -> settled_ends(acts, 2) end)
    assert [%{outcome: "unknown", state: nil}, %{outcome: "verified"}] = ends(acts)
    assert ends_taken(ctx) == 1
  end

  # F-952: an own end whose stop answered unknown, with `Acts`, for each way it can. A delegate
  # whose process runs on is ended by a later try, which claims the same state again.
  describe "an own end whose stop answers unknown, with Acts" do
    test "is claimed again after Sessions met a busy store", ctx do
      {standin, acts, name} = own_end_held(ctx)
      {:ok, held} = await(fn -> Store.hold(Path.join(ctx.dir, "caf.db")) end, scaled(10_000))

      try do
        :ok = __MODULE__.PassedStop.pass(standin)
        first_unknown(acts, "store_busy")
        assert %{status: "running"} = session_row(ctx, name)
      after
        Store.let_go(held)
      end

      ended_again(ctx, acts, name)
    end

    test "is claimed again after Sessions went before it took the stop", ctx do
      {standin, acts, name} = own_end_held(ctx)
      :ok = :sys.suspend(ctx.sessions)
      :ok = __MODULE__.PassedStop.pass(standin)
      {:ok, _} = await(fn -> queued(ctx.sessions) end, scaled(10_000))
      sessions_again(ctx, standin, acts)
      ended_again(ctx, acts, name)
    end

    # Each try refused at once would bring the next by its own cue, a row each time.
    test "is asked once until its retry time while Sessions is down", ctx do
      acts = acts(ctx)
      restart(ctx, acts: acts.pid)
      {id, name} = delivered(ctx)
      quiet_seen(ctx, id)
      Process.exit(ctx.sessions, :kill)
      tick(ctx, 600_000)
      cue(ctx, current(ctx))
      retry = noted(ctx, id)

      for _ <- 1..10 do
        cue(ctx, current(ctx))
        assert noted(ctx, id) == retry
      end

      assert [%{outcome: "failed", reason: reason}] = ends(acts)
      assert reason =~ "no_sessions"
      tick(ctx, 60_000)
      cue(ctx, current(ctx))
      noted(ctx, id)
      assert [_first, _second] = ends(acts)
      assert %{status: "running"} = session_row(ctx, name)
    end

    # The clock stands 1 s short of the retry time once `Delegates` kept it, so its timer has 1 s
    # to wait. Nothing sends a cue after the answer, but the end's own task.
    test "is tried again at its retry time by the timer alone", ctx do
      standin = start_supervised!({__MODULE__.HeldStop, {ctx.sessions, self()}})
      acts = acts(ctx)
      jump = start_supervised!(Supervisor.child_spec({Agent, fn -> 0 end}, id: :jump))

      clock = fn ->
        now = Agent.get(ctx.clock, & &1)
        ms = Agent.get_and_update(jump, &{&1, 0})
        if ms > 0, do: tick(ctx, ms)
        now
      end

      restart(ctx, sessions: standin, acts: acts.pid, clock: clock)
      {id, name} = delivered(ctx)
      quiet_seen(ctx, id)
      tick(ctx, 600_000)
      cue(ctx, current(ctx))
      assert_receive {:stop_held, ^name}, scaled(10_000)

      answered = Agent.get(ctx.clock, & &1)
      Agent.update(jump, fn _ -> 59_000 end)
      :ok = __MODULE__.HeldStop.unknown(standin)
      assert noted(ctx, id) == answered + 60_000
      assert %{tries: 1} = retried(ctx, id)
      assert Agent.get(ctx.clock, & &1) == answered + 59_000

      tick(ctx, 1_000)
      ended(ctx, name)
      {:ok, _} = await(fn -> settled_ends(acts, 2) end)
      assert [%{outcome: "unknown"}, %{outcome: "verified"}] = ends(acts)
    end

    for fix <- [:end, {:end, :force}] do
      test "does not hold #{inspect(fix)} until its retry time", ctx do
        standin = start_supervised!({__MODULE__.HeldStop, {ctx.sessions, self()}})
        restart(ctx, sessions: standin)
        {id, name} = delivered(ctx)
        quiet_seen(ctx, id)
        tick(ctx, 600_000)
        cue(ctx, current(ctx))
        assert_receive {:stop_held, ^name}, scaled(10_000)
        :ok = __MODULE__.HeldStop.unknown(standin)
        noted(ctx, id)

        {:ok, state} = Delegates.fix_state(current(ctx), "main", name)

        assert {:ok, _} =
                 Delegates.fix(current(ctx), "main", name, unquote(Macro.escape(fix)), state)

        ended(ctx, name)
        assert %{tries: 1} = retried(ctx, id)
      end
    end

    # `end_session` was written, so `Stream` reads the delegate ending: no try is due, and the
    # process ends once it reads the line.
    test "ends its delegate though Sessions went after end_session was written", ctx do
      {standin, acts, name} = own_end_held(ctx)
      thaw = frozen(ctx, name)
      :ok = __MODULE__.PassedStop.pass(standin)
      {:ok, _} = await(fn -> ending(ctx, name) end, scaled(10_000))
      sessions = sessions_again(ctx, standin, acts)
      tick(ctx, 60_000)

      # The restarted `Sessions` keeps such a row `stopping`, late at its deadline (F-951).
      late = fn ->
        Sessions.cue(sessions, %{topic: "stream:test", ids: []})
        row = session_row(ctx, name)
        if row.reason == "no_exit", do: {:ok, row}, else: Map.take(row, [:status, :reason])
      end

      assert {:ok, %{status: "stopping"}} = await(late, scaled(10_000))
      cue(ctx, current(ctx))
      thaw.()

      cued = fn ->
        cue(ctx, current(ctx))
        Sessions.cue(sessions, %{topic: "stream:test", ids: []})
        session_status(ctx, name, "ended")
      end

      {:ok, _} = await(cued, scaled(20_000))
      assert [%{outcome: "unknown"}] = ends(acts)
      assert ends_taken(ctx) == 1
    end

    # The late stop's row says so itself: `Sessions` names the end it owes (`ends_owed/2`), and
    # `Delegates` claims none beside it.
    test "is left to Sessions after its deadline, once end_session was written", ctx do
      {standin, acts, name} = own_end_held(ctx)
      frozen(ctx, name)
      :ok = __MODULE__.PassedStop.pass(standin)
      {:ok, _} = await(fn -> ending(ctx, name) end, scaled(10_000))
      tick(ctx, 60_000)
      send(ctx.sessions, {:check, name})
      first_unknown(acts, "no_exit")

      tick(ctx, 60_000)
      cue(ctx, current(ctx))
      cue(ctx, current(ctx))
      assert [%{outcome: "unknown"}] = ends(acts)
      assert {:ok, [%{name: ^name}]} = Sessions.ends_owed(ctx.sessions)
    end

    # A restart of `Delegates` cuts the claim, and its stop, which `Sessions` may take at any
    # later time, stays under way beside the next (`StopClaim.tla`'s Cut and OldAct).
    test "is claimed again after a restart cut it, beside the old stop", ctx do
      {standin, acts, name} = own_end_held(ctx)
      restarted(ctx, standin, acts, name)
      thaw = frozen(ctx, name)
      tick(ctx, 600_000)
      cue(ctx, current(ctx))
      {:ok, _} = await(fn -> session_status(ctx, name, "stopping") end, scaled(10_000))
      :ok = __MODULE__.PassedStop.pass(standin)
      assert_receive {:passed, {:refused, {:not_running, "stopping"}}}, scaled(10_000)
      thaw.()
      ended(ctx, name)
      {:ok, _} = await(fn -> settled_ends(acts, 1) end)
      assert [%{status: "interrupted", state: nil}, %{outcome: "verified"}] = ends(acts)
      assert ends_taken(ctx) == 1
    end

    # EndsItsOwn: the cut stop reaches `Sessions` once the agent runs again as a new process.
    test "cut by a restart, never ends the process its agent was started as since", ctx do
      {standin, acts, name} = own_end_held(ctx)
      restarted(ctx, standin, acts, name)
      %{started_at: old} = session_row(ctx, name)
      tick(ctx, 600_000)
      cue(ctx, current(ctx))
      ended(ctx, name)

      assert {_id, ^name} = delivered(ctx)
      assert %{status: "running", started_at: new, pid: pid} = session_row(ctx, name)
      assert new != old
      :ok = __MODULE__.PassedStop.pass(standin)
      assert_receive {:passed, {:refused, {:other_run, ^new}}}, scaled(10_000)
      assert %{status: "running", pid: ^pid} = session_row(ctx, name)
      assert ends_taken(ctx) == 1
    end

    # The ways out F-631 gave a person: a parent's end, and the operator's forced one.
    for {over, fix} <- [unverified: :end, settled: {:end, :force}] do
      test "cut by a restart, leaves #{inspect(fix)} its way", ctx do
        {standin, acts, name} = own_end_held(ctx)
        restarted(ctx, standin, acts, name)
        {:ok, state} = Delegates.fix_state(current(ctx), "main", name)

        assert {:ok, _} =
                 Acts.claim(acts.pid, "main", name, state, :end, over: unquote(over))

        assert {:ok, _} = Delegates.fix(current(ctx), "main", name, unquote(fix), state)
        :ok = __MODULE__.PassedStop.pass(standin)
        assert_receive {:passed, {:refused, {:not_running, _}}}, scaled(10_000)
        assert ends_taken(ctx) == 1
      end
    end
  end

  # F-556, `Delegate.tla`'s MessageRefused: once its own end has ended a delegate, a parent's
  # message to it is refused at send with what to do next, and stores no row.
  test "a message to a delegate its own end ended is refused, to start it again", ctx do
    {id, name} = delivered(ctx)
    quiet_seen(ctx, id)
    tick(ctx, 600_000)
    cue(ctx, current(ctx))
    ended(ctx, name)

    # F-639: the refusal names the delegate's last status and its report's state.
    assert {:refused, {:ended, said}} =
             Mailbox.message(ctx.mailbox, "main", name, "Rebase on main.")

    assert %{status: "finished", report: "taken", session: "ended", next: next} = said
    assert next =~ "start #{name} again"

    assert {:ok, []} = Mailbox.open_to(ctx.mailbox, name)
  end

  # F-437: a row to the delegate open when the end's task reads `Mailbox`, just before its stop,
  # holds the stop (Sessions refuses only a sending row); the end is tried again after.
  test "an own end finds a row open to its delegate just before the stop, and stops nothing",
       ctx do
    standin = start_supervised!({__MODULE__.OpenOnce, {ctx.mailbox, self()}})
    acts = acts(ctx)
    restart(ctx, mailbox: standin, acts: acts.pid)
    {id, name} = delivered(ctx)
    quiet_seen(ctx, id)
    :ok = __MODULE__.OpenOnce.arm(standin, current(ctx))
    tick(ctx, 600_000)
    cue(ctx, current(ctx))
    assert_receive {:open_told, ^name}, scaled(10_000)
    ended(ctx, name)

    # The first try's stop was not made: its claim failed with the row it found open, and the
    # second's stopped it.
    assert [first, second] = Enum.sort_by(ends(acts), & &1.id)
    assert %{outcome: "failed", reason: reason} = first
    assert reason =~ "open"
    assert %{outcome: "verified"} = second
  end

  # F-344, `Team.tla`'s RowWalked, ReadInBound and Walked: on a live tree a parent's stop of its
  # finished, idle delegate answered unknown on every try, its state read waiting behind a
  # settle of every finished row. Here 150 finished rows are written to the test's own tables:
  # 140 whose agent ended, and 10 interactive ones with no report yet, whose transcript's text a
  # stand-in holds one row at a time. The stop's state read and its act are each answered
  # between two rows, while the settle is still held; and a row that can no longer move is not
  # walked, though the delegate list and the cap show it as before. Each hold is announced; its
  # bound covers what comes before it: a served call's own reads of `Stream`, which a loaded
  # host makes slow.
  @hold 30_000
  test "a stop is answered between two rows of a settle, and an ended row is not walked", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    wait = caller(ctx, u, 10_000)
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    assert_receive {:took, {:ok, _}}, scaled(10_000)
    assert {:ok, :delivered} = settle(wait, :written)
    stream_row(ctx, id, & &1.idle)

    ended = for i <- 1..140, do: finished_row(ctx, "app-old-#{i}", "ended")
    running = for i <- 1..10, do: running_row(ctx, "app-live-#{i}")

    standin = start_supervised!({__MODULE__.HeldTranscripts, self()})
    # A budget past every hold, so only the test lets a held row go.
    delegates = restart(ctx, transcripts: standin, row_budget: scaled(120_000))

    # Its first settle holds at the first running row; the state read comes meanwhile.
    assert_receive {:holding, ^standin}, scaled(@hold)
    between = &between(delegates, standin, &1, 4)
    assert {:ok, %{report: "taken"} = state} = between.(&Delegates.fix_state(&1, "main", name))

    # The stop's act, the same way: answered while the settle holds at a later row.
    assert {:ok, :stopped} = between.(&Delegates.fix(&1, "main", name, :end, state))
    :ok = __MODULE__.HeldTranscripts.release(standin, false)

    {:ok, _} =
      await(fn -> with %{status: "ended"} = row <- session_row(ctx, name), do: {:ok, row} end)

    # The settle by a cue walks each running row once, and no settle walks a row that ended. A
    # wake may bring one more settle at any time, so the trace begins and ends with the process
    # suspended: it holds whole settles only, and the first is the cue's.
    cue(ctx, delegates)
    :ok = :sys.suspend(delegates, scaled(@hold))
    session = trace_settles(delegates)
    Delegates.cue(delegates, %{topic: "stream:test", ids: []})
    :ok = :sys.resume(delegates, scaled(@hold))
    state_of(delegates)
    :ok = :sys.suspend(delegates, scaled(@hold))
    ref = :trace.delivered(session, delegates)
    assert_receive {:trace_delivered, ^delegates, ^ref}, scaled(5_000)
    :trace.session_destroy(session)
    :ok = :sys.resume(delegates, scaled(@hold))
    assert [by_cue | by_wakes] = walked(delegates, [])
    assert Enum.sort(by_cue) == Enum.sort(running)
    assert Enum.all?(by_wakes, &(&1 -- running == []))

    # The list and the cap are as before: every ended row finished with its report taken, and
    # only the running ones hold their parent's cap.
    latest = Map.new(Table.latest(ctx.dtable, "test"), &{&1.id, &1})

    for row_id <- [id | ended],
        do: assert(%{status: "finished", report: "taken"} = latest[row_id])

    for row_id <- running, do: assert(%{status: "running", report: "none"} = latest[row_id])

    assert Agents.children(ctx.agents, "main") == length(running)
  end

  # F-636: a start's call waited for the whole settle, and the settle's answers to its lease and
  # its call of `Sessions` with it, so on a host with many rows whose steps ran to their budget a
  # start passed its caller's 300 s with no row written. Here the settle holds at each of six
  # running rows in turn. The start is asked at the first hold, and its row is written and its
  # answer comes while rows are still left to walk.
  test "a start is answered between two rows of a settle", ctx do
    projects = Map.update!(ctx.dopts[:projects], "app", &%{&1 | cap: 10})
    running = for i <- 1..6, do: running_row(ctx, "app-live-#{i}")
    standin = start_supervised!({__MODULE__.HeldTranscripts, self()})
    # A budget past every hold, so only the test lets a held row go.
    delegates =
      restart(ctx, transcripts: standin, projects: projects, row_budget: scaled(120_000))

    assert_receive {:holding, ^standin}, scaled(@hold)

    task =
      Task.async(fn ->
        Delegates.start_delegate(delegates, "main", "app", "unit/new", "opus", "Go.")
      end)

    {:ok, _} = await(fn -> queued(delegates) end)
    assert {:ok, %{id: id, name: name}, rows} = answered_between(task, delegates, standin, 1)
    # The ask for its bound (F-901), its call and the answer of its call of `Sessions`, each at a
    # boundary of its own at most.
    assert rows <= 3 and rows < length(running)
    assert %{name: ^name, status: status} = Table.get(ctx.dtable, id)
    assert status in ~w(starting running)
    :ok = __MODULE__.HeldTranscripts.release(standin, false)

    # The task whose answer the settle took ends: its monitor went with its answer (F-757), so
    # no `:DOWN` of it comes, which would end the process. The second call follows any that did.
    :sys.get_state(delegates, scaled(@hold))
    :sys.get_state(delegates, scaled(@hold))
    assert Process.alive?(delegates)
  end

  # F-638: a free seat was asked for only at its own row's step of a settle, so on a host with
  # many rows four messages to finished delegates waited about 107 s for their seats, though
  # each was then granted at once. Here the settle holds at each of six running rows in turn.
  # The message comes at the first hold, and its seat is asked for while rows are left to walk.
  test "a free seat is asked for between two rows of a settle", ctx do
    ctx = with_seats(ctx, 2)
    one = finished(ctx, "unit/one")
    %{name: name} = Table.get(ctx.dtable, one)
    running = for i <- 1..6, do: running_row(ctx, "app-live-#{i}")
    standin = start_supervised!({__MODULE__.HeldTranscripts, self()})
    more = [transcripts: standin, scheduler: ctx.scheduler, row_budget: scaled(120_000)]
    delegates = restart(ctx, more)
    assert_receive {:holding, ^standin}, scaled(@hold)

    {:ok, {:queued, mid}} = Mailbox.message(mailbox(ctx), "main", name, "Again.")
    # As the app's wiring cues Delegates at Mailbox's write.
    Delegates.cue(delegates, %{topic: "mailbox", ids: [mid]})
    assert {:ok, rows} = asked_between(ctx, standin, one, mid, 1)
    assert rows < length(running)
    :ok = __MODULE__.HeldTranscripts.release(standin, false)
    {:ok, _} = mailbox_until(ctx, mid, &(&1.status == "delivered"))
  end

  # F-654 (`Team.tla`'s NoLostAsk): a seat pass reads only the addressees of the rows Mailbox
  # stored above its mark. The test casts only `:seats`, the seat half of a `mailbox` cue
  # (`cue/2`), so no settle walks the rows and asks for a seat at the row's own step.
  describe "a seat pass reads only the rows stored since the last (F-654)" do
    test "a row stored during a pass asks for its seat at the next pass", ctx do
      ctx = with_seats(ctx, 2)
      one = finished(ctx, "unit/one")
      two = finished(ctx, "unit/two")
      [%{name: name1}, %{name: name2}] = [Table.get(ctx.dtable, one), Table.get(ctx.dtable, two)]
      real = mailbox(ctx)
      standin = start_supervised!({__MODULE__.StoringMailbox, real})
      delegates = restart(ctx, mailbox: standin, scheduler: ctx.scheduler)
      # Its first pass, every name, asks for nothing: no row is open to either. The start casts
      # it while this read may be queued already, so a second read follows it.
      state_of(delegates)
      state_of(delegates)
      assert %{seat: "free", asked_for: nil} = Table.get(ctx.dtable, two)

      # Row 2 is stored after the pass read Mailbox, and its cue comes as the pass runs.
      :ok =
        __MODULE__.StoringMailbox.arm(standin, fn ->
          {:ok, {:queued, _}} = Mailbox.message(real, "main", name2, "Two.")
          GenServer.cast(delegates, :seats)
        end)

      {:ok, {:queued, mid1}} = Mailbox.message(real, "main", name1, "One.")
      GenServer.cast(delegates, :seats)

      # Row 1's seat is asked for at once, and row 2's at the pass its own cue makes.
      {:ok, _} = await(fn -> {:ok, Table.get(ctx.dtable, one)} end, &(&1.asked_for == mid1))

      {:ok, %{asked_for: mid2}} =
        await(fn -> {:ok, Table.get(ctx.dtable, two)} end, &(&1.asked_for != nil))

      assert mid2 > mid1
      {:ok, _} = mailbox_until(ctx, mid1, &(&1.status == "delivered"))
      {:ok, _} = mailbox_until(ctx, mid2, &(&1.status == "delivered"))
    end

    test "a new process's first pass asks for a seat whose row came while none ran", ctx do
      ctx = with_seats(ctx, 2)
      one = finished(ctx, "unit/one")
      %{name: name} = Table.get(ctx.dtable, one)
      Process.exit(current(ctx), :kill)
      {:ok, {:queued, mid}} = Mailbox.message(mailbox(ctx), "main", name, "Again.")

      restart(ctx, scheduler: ctx.scheduler)
      {:ok, _} = await(fn -> {:ok, Table.get(ctx.dtable, one)} end, &(&1.asked_for == mid))
      {:ok, _} = mailbox_until(ctx, mid, &(&1.status == "delivered"))
    end
  end

  # F-654: what one `mailbox` cue's seat pass costs Delegates on a host with many delegates, as
  # in the field: 900 latest rows, 500 of them finished with their seat free and all but 3 of
  # those with their agent ended, and 200 cues, each after one row stored to the main. Prints
  # the reductions and the wall time per pass. Run it with `--only measure`.
  @tag :measure
  test "a seat pass's cost on a host of 900 delegates", ctx do
    ctx = with_seats(ctx, 4)

    for i <- 1..900 do
      id = finished_row(ctx, "app-many-#{i}", if(i <= 3, do: "running", else: "ended"))
      if i <= 500, do: :ok = Table.update(ctx.dtable, id, seat: "free")
    end

    delegates = restart(ctx, scheduler: ctx.scheduler)
    # Its start's settle and first pass, which the start casts, are done before the measure.
    :sys.get_state(delegates, scaled(60_000))
    :sys.get_state(delegates, scaled(60_000))
    {:reductions, before} = Process.info(delegates, :reductions)
    # The time of each pass alone, from its cast to the read after it; not the row's store.
    took =
      for i <- 1..200, reduce: 0 do
        took ->
          {:ok, {:queued, _}} =
            Mailbox.notify(mailbox(ctx), "main", "Note #{i}.", key: "n#{i}", mode: :next_turn)

          began = System.monotonic_time(:microsecond)
          GenServer.cast(delegates, :seats)
          :sys.get_state(delegates, scaled(60_000))
          took + System.monotonic_time(:microsecond) - began
      end

    {:reductions, now} = Process.info(delegates, :reductions)

    IO.puts(
      "seat pass: #{div(now - before, 200)} reductions and " <>
        "#{Float.round(took / 200 / 1000, 2)} ms per cue, 200 cues"
    )
  end

  # F-355 (F-344's new-2): a stop's state read began with a read of `Stream`, bounded at 5 s, and
  # on a loaded host a lone one took 6.6 s, so the stop answered unknown with no settle in its
  # way. The state needs only `Stream`'s rows as it last folded them. Here `Stream` holds every
  # read past 5 s, never answered: the state read and the stop answer without one. With the rows
  # held too, the state read answers before its caller's bound, naming the step that ran out.
  test "a stop's state read answers within its bound while Stream's read is held", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    wait = caller(ctx, u, 10_000)
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    assert_receive {:took, {:ok, _}}, scaled(10_000)
    assert {:ok, :delivered} = settle(wait, :written)
    stream_row(ctx, id, & &1.idle)

    standin = start_supervised!({__MODULE__.SlowStream, {ctx.stream, self()}})
    delegates = restart(ctx, stream: standin)
    # Its starting settle reads no log either (F-360).
    :sys.get_state(delegates, scaled(@hold))
    refute_received {:stream_read, ^standin}

    assert {:ok, %{report: "taken", gone: false} = state} =
             Delegates.fix_state(delegates, "main", name)

    refute_received {:stream_read, ^standin}
    assert {:ok, :stopped} = Delegates.fix(delegates, "main", name, :end, state)
    refute_received {:stream_read, ^standin}

    :ok = __MODULE__.SlowStream.hold_rows(standin)
    assert {:unknown, {:timeout, :stream_rows}} = Delegates.fix_state(delegates, "main", name)
  end

  # F-355's new-2: a stop's state is `Stream`'s row as last folded, up to one interval old, and
  # `end_session` would cut a turn that runs. Here the rows `Delegates` reads are frozen at the
  # state read, and the delegate then begins a turn by itself (a later `init` while idle, as a
  # background command's end wakes it). `fix/5`'s read again of the rows still finds the claimed
  # state; its read of the session's log, just before it acts, finds the turn: the stop is
  # refused `moved`, and the delegate still runs.
  test "a stop is refused moved by a turn the delegate began since the fold", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    wait = caller(ctx, u, 10_000)
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    assert_receive {:took, {:ok, _}}, scaled(10_000)
    assert {:ok, :delivered} = settle(wait, :written)
    %{session: sid} = stream_row(ctx, id, & &1.idle)

    standin = start_supervised!({__MODULE__.FrozenStream, ctx.stream})
    delegates = restart(ctx, stream: standin)
    :sys.get_state(delegates, scaled(@hold))
    assert {:ok, %{report: "taken"} = state} = Delegates.fix_state(delegates, "main", name)
    :ok = __MODULE__.FrozenStream.freeze(standin)

    init = JSON.encode!(%{type: "system", subtype: "init", session_id: sid})
    File.write!(Path.join(Stream.dir(ctx.dir, sid), "events.jsonl"), init <> "\n", [:append])

    assert {:refused, {:moved, %{offset: offset}}} =
             Delegates.fix(delegates, "main", name, :end, state)

    assert offset > state.offset
    assert %{status: "running"} = session_row(ctx, name)
    assert %{gone: false, idle: false} = stream_row(ctx, id, &(not &1.idle))
  end

  # F-513, StopClaim.tla's NoOffsetHeadless: a headless stop keeps the offset in what it
  # compares, since only equal offsets say `Stream`'s fold still shows the turn as it is. A line
  # that starts no turn, written between the claim and the act, still refuses it moved.
  test "a headless stop is refused moved by any line written since its claim", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    wait = caller(ctx, u, 10_000)
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    assert_receive {:took, {:ok, _}}, scaled(10_000)
    assert {:ok, :delivered} = settle(wait, :written)
    %{session: sid} = stream_row(ctx, id, & &1.idle)

    assert {:ok, %{status: "finished", report: "taken"} = state} =
             Delegates.fix_state(ctx.delegates, "main", name)

    line = JSON.encode!(%{type: "system", subtype: "status", session_id: sid})
    File.write!(Path.join(Stream.dir(ctx.dir, sid), "events.jsonl"), line <> "\n", [:append])

    assert {:refused, {:moved, %{offset: offset}}} =
             Delegates.fix(ctx.delegates, "main", name, :end, state)

    assert offset > state.offset
    assert %{status: "running"} = session_row(ctx, name)
  end

  # F-355 (F-344's new-1): one interactive row's step made several reads, 5 s each, which
  # together could pass the 15 s a fix's call waits for one row. Its reads now share one budget.
  # Here the first row's first read is held and never answered: its step ends at its budget,
  # logged once, and the next row is walked.
  test "a row's step past its budget ends, and the next row is walked", ctx do
    names = for i <- 1..2, do: "app-live-#{i}"
    for name <- names, do: running_row(ctx, name)
    standin = start_supervised!({__MODULE__.BudgetTranscripts, self()})

    {{first, second}, log} =
      own_log(fn ->
        restart(ctx, transcripts: standin, row_budget: @subject_read_budget)
        assert_receive {:read, first, ^standin}, scaled(@hold)
        assert_receive {:read, second, ^standin}, scaled(@hold)
        {first, second}
      end)

    assert ["sid-" <> held, "sid-" <> next] = [first, second]
    assert Enum.sort([held, next]) == names
    log = own(log, current(ctx))
    assert [_] = Regex.scan(~r/\(#{held}\) took \d+ ms of its 1000 ms budget/, log)
    # F-636: the read that held it is named, with the time it was given.
    assert log =~ ~r/its read transcript_text ran out of the \d+ ms it was given/
    refute log =~ "(#{next})"
  end

  # F-839: some 50 finished delegates whose transcript reads each ran out of the 7.5 s row
  # budget held one settle for about 8 minutes, and a fix's call waited for up to a row. Their
  # reads now share one budget per settle. Here no read is answered: each settle reads one row,
  # cut at the shared budget, and its timer, not a cue, brings the next, which reads the
  # longest unread row. A parent's end is answered meanwhile.
  #
  # The end's state read and its act wait for the read that runs. With a row's budget for the
  # shared one, both took 7 610 ms. The bound is under one row's budget and is not scaled: past
  # that budget a pass would prove nothing.
  @subject_row_budget 7_500
  @subject_answer 5_000
  test "finished rows' reads share one budget per settle, and each is read in turn", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    wait = caller(ctx, u, 10_000)
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    assert_receive {:took, {:ok, _}}, scaled(10_000)
    assert {:ok, :delivered} = settle(wait, :written)
    stream_row(ctx, id, & &1.idle)

    names = for i <- 1..4, do: "app-live-#{i}"
    for live <- names, do: finished_row(ctx, live, "running")
    # A chunk's `sh`: it names its file, then waits on a pipe nobody writes until it is ended.
    [sh, read, never] = for f <- ~w(sh read never), do: Path.join(ctx.dir, "silent-" <> f)
    {_, 0} = System.cmd(program!(:mkfifo), [never])
    File.write!(read, "")
    File.write!(sh, "#!/bin/sh\necho \"$4\" >> '#{read}'\nread -r _ < '#{never}'\n")
    File.chmod!(sh, 0o755)
    standin = start_supervised!({__MODULE__.SilentTranscripts, programs(host(), %{sh: sh})})

    {{reads, stopped}, log} =
      own_log(fn ->
        delegates =
          restart(ctx,
            transcripts: standin,
            row_budget: @subject_row_budget,
            finished_budget: @subject_finished_budget
          )

        {:ok, reads} =
          await(
            fn ->
              paths = read |> File.read!() |> String.split("\n", trim: true)
              of = &(&1 |> Path.basename(".jsonl") |> String.replace_prefix("sid-", ""))
              if length(paths) >= 5, do: {:ok, paths |> Enum.take(5) |> Enum.map(of)}
            end,
            # The order and the shared budget are the subject here, not how soon five are read.
            scaled(30_000)
          )

        {ms, stopped} =
          :timer.tc(
            fn ->
              {:ok, state} = Delegates.fix_state(delegates, "main", name)
              Delegates.fix(delegates, "main", name, :end, state)
            end,
            :millisecond
          )

        assert ms < @subject_answer
        {reads, stopped}
      end)

    # Each row in turn, the longest unread first: all four before any again.
    assert Enum.sort(Enum.take(reads, 4)) == names
    assert List.last(reads) == hd(reads)
    assert {:ok, :stopped} = stopped

    # Every read was cut at the shared budget, not at a row's.
    log = own(log, current(ctx))
    given = for [_, ms] <- Regex.scan(~r/ran out of the (\d+) ms it was given/, log), do: ms
    assert given != []
    assert Enum.all?(given, &(String.to_integer(&1) <= 500))
    refute log =~ "of its #{@subject_row_budget} ms budget"
  end

  # F-360 (F-355's new-1): after the walk, the idle pass read each running row's state and the
  # rows open to it in `Mailbox` (5 s each), with no call served until it was done. Its rows are
  # now steps of the settle as the walk's are. Here three quiet delegates idle with no report,
  # and a `Mailbox` stand-in holds the idle pass's read of the rows open to one of them, then the
  # next. A state read sent at the first hold is answered before the pass reaches the second.
  # Only a row whose notice is due asks for itself (F-927), so the bound is over at once.
  test "a fix's state read is answered between two rows of the idle pass", ctx do
    projects = ctx.dopts[:projects]
    projects = %{projects | "app" => %{projects["app"] | cap: 3}}
    restart(ctx, idle_bound: @subject_idle_bound, projects: projects)

    names =
      for i <- 1..3 do
        assert {:ok, %{id: id, name: name, brief_uuid: u}} =
                 Delegates.start_delegate(
                   current(ctx),
                   "main",
                   "app",
                   "unit/q#{i}",
                   "opus",
                   "quiet"
                 )

        stream_row(ctx, id, &(&1.idle and &1.messages[u].state == :delivered))
        name
      end

    standin = start_supervised!({__MODULE__.HeldMailbox, {mailbox(ctx), self()}})
    # A budget past every hold, so only the test's word ends a held row.
    opts = [idle_bound: 0, projects: projects, mailbox: standin, row_budget: scaled(120_000)]
    delegates = restart(ctx, opts)
    assert_receive {:holding_open, held, ^standin}, scaled(@hold)
    name = Enum.find(names, &(&1 != held))
    assert {:ok, %{status: "running"}} = idle_between(delegates, standin, name, held, 2)
    :ok = __MODULE__.HeldMailbox.release(standin, false)
  end

  # F-360 (F-355's new-4): a restarted `Delegates` began with a `Stream.read` (5 s) before its
  # first settle, and every call to it, a fix's among them, waited behind that read. Here
  # `Stream` holds every read, never answered. A state read sent as soon as it has restarted
  # answers, and no read was asked, before it or after its first settle.
  test "a restarted Delegates answers a fix's state read while Stream's read is held", ctx do
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
    wait = caller(ctx, u, 10_000)
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    assert_receive {:took, {:ok, _}}, scaled(10_000)
    assert {:ok, :delivered} = settle(wait, :written)
    stream_row(ctx, id, & &1.idle)

    standin = start_supervised!({__MODULE__.SlowStream, {ctx.stream, self()}})
    delegates = restart(ctx, stream: standin)
    assert {:ok, %{report: "taken"}} = Delegates.fix_state(delegates, "main", name)
    refute_received {:stream_read, ^standin}
    :sys.get_state(delegates, scaled(@hold))
    refute_received {:stream_read, ^standin}
  end

  # F-393 (F-360's new-3): since no read of every log is asked, a `Stream` with no interval
  # would fold nothing for it. The part stops by name.
  test "a Stream with no interval stops Delegates by name", ctx do
    db = Path.join(ctx.dir, "still.db")
    still = [programs: programs(), holder: ctx.holder, home: ctx.dir, db: db]
    still = start_supervised!(Supervisor.child_spec({Stream, still}, id: :still))
    assert {:ok, nil} = Stream.interval(still)
    assert {:ok, 100} = Stream.interval(ctx.stream)

    opts = ctx.dopts |> Keyword.put(:mailbox, mailbox(ctx)) |> Keyword.put(:stream, still)
    # Asked after the start (F-739): the start answers, then the part stops, by that name.
    assert {:ok, {_, ref}} = :gen_server.start_monitor(Delegates, opts, [])
    assert_receive {:DOWN, ^ref, :process, _, {:bad, :stream_interval}}

    # An answer that comes at once spends the tree's budget, three restarts in 5 s, at once
    # (the design's "A start waits on nothing"): the tree ends, and its own supervisor decides.
    child = Supervisor.child_spec({Delegates, opts}, id: :delegates)
    budget = [strategy: :rest_for_one, max_restarts: 3, max_seconds: 5]
    Process.flag(:trap_exit, true)
    {:ok, tree} = Supervisor.start_link([child], budget)
    assert_receive {:EXIT, ^tree, :shutdown}, scaled(5_000)
  end

  # F-877: nor is a transcript that only this process reads one that moved.
  test "a Transcripts with no interval stops Delegates by name", ctx do
    db = Path.join(ctx.dir, "still.db")
    still = [programs: programs(), accounts: ["work"], db: db]
    still = start_supervised!(Supervisor.child_spec({Transcripts, still}, id: :still))
    assert {:ok, nil} = Transcripts.interval(still)
    assert {:ok, 3_600_000} = Transcripts.interval(ctx.dopts[:transcripts])

    opts = ctx.dopts |> Keyword.put(:mailbox, mailbox(ctx)) |> Keyword.put(:transcripts, still)
    assert {:ok, {_, ref}} = :gen_server.start_monitor(Delegates, opts, [])
    assert_receive {:DOWN, ^ref, :process, _, {:bad, :transcripts_interval}}, scaled(5_000)
  end

  # F-153's new-7 (`Team.tla`'s RefusedEnded): a start refused once its call reached Sessions,
  # its process gone with no report, as the first end-to-end run left one whose init never
  # came. No process of it runs again, so its agent row is ended, and it holds its parent's end
  # and cap no more. The refusal is written here as the late answer wrote it.
  test "a start refused after its process ran is ended, and frees its parent", ctx do
    hold(ctx)
    assert {:ok, %{id: id, name: name}} = start(ctx, "app", "unit/one")
    Table.update(ctx.dtable, id, status: "refused", reason: "ended")
    kill_delegate(ctx, id, [])

    {:ok, _} =
      await(fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        Sessions.viewer_argv(ctx.sessions, name)
        cue(ctx, current(ctx))
        with %{status: "ended"} = row <- session_row(ctx, name), do: {:ok, row}
      end)

    assert %{status: "refused", resumes: 0, report: "none"} = Table.get(ctx.dtable, id)
    assert Agents.children(ctx.agents, "main") == 0
    assert {:ok, %{id: two}} = start(ctx, "app", "unit/two")
    assert two != id
  end

  # Delegate.tla's Report: handed once, under the brief's key, across restarts of Delegates.
  test "a report Mailbox did not take is handed again, once taken never twice", ctx do
    mailbox = mailbox(ctx)
    standin = {__MODULE__.UnansweredMailbox, {mailbox, :report, self()}}
    restart(ctx, mailbox: start_supervised!(standin))
    assert {:ok, %{id: id, brief_uuid: u}} = start(ctx, "app", "unit/one")
    {:ok, %{report: "held", text: "done " <> _}} = cue_until(ctx, id, &(&1.status == "finished"))
    restart(ctx)
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))

    assert {:ok, %{kind: "reply", from: "app-unit-one", to: "main"}} =
             Mailbox.answer_to(mailbox, u)

    restart(ctx)
    cue(ctx, current(ctx))
    assert [_] = for(r <- Mailbox.Table.open_rows(ctx.mtable), r.reply_to == u, do: r)
  end

  # F-1104 (`ReportWaits.tla`): the app's word that the running turn's report may wait.
  describe "the word that a running turn's report may wait" do
    setup ctx do
      hold(ctx)
      assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", "unit/one")
      stream_row(ctx, id, &(is_integer(&1.began) and &1.requests["req-" <> u] != nil))
      {:ok, id: id, name: name, brief: u, until: Agent.get(ctx.clock, & &1) + 7_200_000}
    end

    test "makes its report news until then, and no later turn's", ctx do
      assert {:ok, :waits} = waits(ctx)
      until = ctx.until
      assert %{status: "queued", wake: 2, news_until: ^until} = reports(ctx)
      assert reports(ctx).text == "done #{ctx.brief}"
      # The work ended red: the app wakes the delegate, and nothing of the word is undone.
      assert %{status: "queued", wake: 1, news_until: nil} = asks(ctx, "It is red.")
    end

    # `Break_ReportWaits_MemoryWord` and `Break_ReportWaits_MemoryTime`.
    test "holds after a restart, before its turn ends and while its report is held", ctx do
      assert {:ok, :waits} = waits(ctx)
      standin = {__MODULE__.UnansweredMailbox, {mailbox(ctx), :report, self()}}
      restart(ctx, mailbox: start_supervised!(standin))
      allow(ctx, ctx.id, ctx.brief)
      {:ok, %{report: "held"}} = cue_until(ctx, ctx.id, &(&1.status == "finished"))
      restart(ctx)
      until = ctx.until
      assert %{status: "queued", wake: 2, news_until: ^until} = reports(ctx)
    end

    test "counts for the reply to a message in its turn too", ctx do
      reports(ctx)
      hold(ctx)
      {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", ctx.name, "Go on.")
      {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
      # Claude Code begins each turn with an `init`. The stand-in writes its first one only.
      %{session_id: sid} = session_row(ctx, ctx.name)
      init = JSON.encode!(%{type: "system", subtype: "init", session_id: sid})
      File.write!(Path.join([ctx.dir, "streams", sid, "events.jsonl"]), [init, "\n"], [:append])
      stream_row(ctx, ctx.id, &(is_integer(&1.began) and &1.requests["req-" <> mu] != nil))
      assert {:ok, :waits} = waits(ctx)
      allow(ctx, ctx.id, mu)
      until = ctx.until
      assert %{status: "queued", wake: 2, news_until: ^until} = answer_to(ctx, mu)
    end

    # `Break_ReportWaits_FailureWaits`.
    test "does not hold for a turn that ends with an error", ctx do
      assert {:ok, :waits} = waits(ctx)
      {:ok, state} = Delegates.fix_state(current(ctx), "main", ctx.name)
      {:ok, _} = Delegates.fix(current(ctx), "main", ctx.name, :interrupt, state)
      {:ok, _} = cue_until(ctx, ctx.id, &(&1.report == "taken"))
      row = answer_to(ctx, ctx.brief)
      assert %{subtype: "error_during_execution", wake: 1, news_until: nil} = row
    end

    # `Break_ReportWaits_GoneWaits`: the resumed process runs a turn of its own.
    test "does not hold for the turn of a resumed process", ctx do
      assert {:ok, :waits} = waits(ctx)
      File.rm!(Path.join(ctx.dir, "hold"))
      kill_delegate(ctx, ctx.id, [])
      {:ok, _} = resumed(ctx, ctx.id)
      {:ok, _} = cue_until(ctx, ctx.id, &(&1.report == "taken"))
      assert %{wake: 1, news_until: nil} = answer_to(ctx, ctx.brief)
    end

    test "taken back while the turn runs leaves its report to wake", ctx do
      assert {:refused, :no_word} = Delegates.report_wakes(current(ctx), ctx.name)
      assert {:ok, :waits} = waits(ctx)
      assert {:ok, :wakes} = Delegates.report_wakes(current(ctx), ctx.name)
      assert {:refused, :no_word} = Delegates.report_wakes(current(ctx), ctx.name)
      assert %{status: "queued", wake: 1, news_until: nil} = reports(ctx)
    end

    # `Break_ReportWaits_BackLeaves`.
    test "taken back while the report waits makes it due, and says so again", ctx do
      assert {:ok, :waits} = waits(ctx)
      %{id: id} = reports(ctx)

      for _ <- 1..2,
          do: assert({:ok, {:due, [^id]}} = Delegates.report_wakes(current(ctx), ctx.name))

      assert %{status: "queued", wake: 1} = answer_to(ctx, ctx.brief)
      :ok = Mailbox.Table.update(ctx.mtable, id, status: "delivered")
      assert {:refused, :already_in} = Delegates.report_wakes(current(ctx), ctx.name)
    end

    # `Break_ReportWaits_HeldKeeps`.
    test "taken back while its report is held leaves the report to wake", ctx do
      assert {:ok, :waits} = waits(ctx)
      standin = {__MODULE__.UnansweredMailbox, {mailbox(ctx), :report, self()}}
      restart(ctx, mailbox: start_supervised!(standin))
      allow(ctx, ctx.id, ctx.brief)
      {:ok, _} = cue_until(ctx, ctx.id, &(&1.report == "held"))
      # No cue came since this restart, so the report is still held.
      restart(ctx)
      answer = Delegates.report_wakes(current(ctx), ctx.name)
      assert match?({:ok, :wakes}, answer) or match?({:ok, {:due, [_]}}, answer)
      assert %{status: "queued", wake: 1} = reports(ctx)
    end

    test "is refused for a bad time, an unknown name, and with no turn running", ctx do
      now = Agent.get(ctx.clock, & &1)
      says = &Delegates.report_waits(current(ctx), &1, &2)
      bad = [now, now + 8 * 86_400_000, div(now, 1000), nil]
      for until <- bad, do: assert({:refused, {:bad, :until}} = says.(ctx.name, until))
      assert {:ok, :waits} = says.(ctx.name, now + 86_400_000)
      assert {:refused, {:no_delegate, "app-none"}} = says.("app-none", ctx.until)

      assert {:refused, {:no_delegate, "app-none"}} =
               Delegates.report_wakes(current(ctx), "app-none")

      reports(ctx)
      stream_row(ctx, ctx.id, & &1.idle)
      assert {:refused, :no_turn} = says.(ctx.name, ctx.until)
    end

    # `Break_ReportWaits_EndDrops` and `Break_ReportWaits_EndTwice`.
    test "leaves the report to an end, which takes it once, and then the delegate goes", ctx do
      assert {:ok, :waits} = waits(ctx)
      %{id: id, text: text} = reports(ctx)
      assert {:ok, %{id: ^id, text: ^text}} = Mailbox.take_report(ctx.mailbox, "main", ctx.name)
      assert {:ok, _} = Mailbox.told(ctx.mailbox, id, :written)
      assert %{status: "delivered"} = Mailbox.Table.get(ctx.mtable, id)
      assert {:refused, :already_in} = Delegates.report_wakes(current(ctx), ctx.name)
    end

    defp waits(ctx), do: Delegates.report_waits(current(ctx), ctx.name, ctx.until)

    # The held turn ends, and its report is stored.
    defp reports(ctx) do
      if Table.get(ctx.dtable, ctx.id).status == "running", do: allow(ctx, ctx.id, ctx.brief)
      {:ok, _} = cue_until(ctx, ctx.id, &(&1.report == "taken"))
      answer_to(ctx, ctx.brief)
    end

    # The reply to a message of the parent's in a turn of its own.
    defp asks(ctx, text) do
      File.rm!(Path.join(ctx.dir, "hold"))
      {:ok, {:queued, m}} = Mailbox.message(ctx.mailbox, "main", ctx.name, text)
      {:ok, %{uuid: mu}} = mailbox_until(ctx, m, &(&1.status == "delivered"))
      answer_to(ctx, mu)
    end

    defp answer_to(ctx, uuid) do
      {:ok, row} =
        await(fn ->
          cue(ctx, current(ctx))
          ok(Mailbox.Table.answer(ctx.mtable, uuid))
        end)

      row
    end
  end

  # `Break_ReportWaits_CleanEarly`: a seat is freed once the report is delivered.
  test "a delegate whose report waits keeps its seat until the report is delivered", ctx do
    ctx = with_seats(ctx, 1)
    hold(ctx)
    {:ok, %{id: id, name: name, brief_uuid: u}} = begin(ctx, "unit/one")
    stream_row(ctx, id, &(is_integer(&1.began) and &1.requests["req-" <> u] != nil))
    until = Agent.get(ctx.clock, & &1) + 7_200_000
    assert {:ok, :waits} = Delegates.report_waits(current(ctx), name, until)
    allow(ctx, id, u)
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    mailbox_cued(ctx)
    cue(ctx, current(ctx))
    assert %{status: "queued", wake: 2, id: row} = Mailbox.Table.answer(ctx.mtable, u)
    assert %{seat: nil} = Table.get(ctx.dtable, id)
    assert %{status: "running"} = session_row(ctx, name)
    :ok = Mailbox.Table.update(ctx.mtable, row, status: "delivered")
    mailbox_cued(ctx)
    {:ok, _} = cue_until(ctx, id, &(&1.seat == "free"))
  end

  # F-975: with no answer to whether an end is still to come, no report is taken. The result stays
  # in `Stream`'s stored fold, and is the report once `Mailbox` answers.
  test "a report waits for a Mailbox that does not say whether an end is due", ctx do
    standin = {__MODULE__.UnansweredMailbox, {mailbox(ctx), :notices, self()}}
    restart(ctx, mailbox: start_supervised!(standin))
    assert {:ok, %{id: id}} = start(ctx, "app", "unit/one")

    {:ok, _} =
      await(fn ->
        cue(ctx, current(ctx))

        receive do
          {:unanswered, :notices} -> {:ok, :asked}
        after
          0 -> :not_asked
        end
      end)

    # A call after the settle: what it did with no answer is done.
    cue(ctx, current(ctx))
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)
    restart(ctx)
    {:ok, %{text: "done " <> _}} = cue_until(ctx, id, &(&1.report == "taken"))
  end

  # At a start the parts come up after `Delegates`, and an idle delegate brings no cue. So its
  # first ask has no answer, and the report must not wait a whole rest for the next one.
  test "a report comes soon after the parts answer, with no cue", ctx do
    parts = start_supervised!({Agent, fn -> {:unknown, :down} end}, id: :parts)
    test = self()

    runs = fn _name, _ms ->
      answer = Agent.get(parts, & &1)
      send(test, {:asked, answer})
      answer
    end

    opts = [runs: runs, run_ends: fn _name, _ms -> {:ok, []} end, again_after: 50]
    restart(ctx, opts)
    assert {:ok, %{id: id, brief_uuid: u}} = start(ctx, "app", "unit/one")
    stream_row(ctx, id, &(&1.idle and &1.messages[u].result != nil))
    cue(ctx, current(ctx))
    assert_receive {:asked, {:unknown, :down}}, scaled(5_000)
    # No other cue brings the next ask before its time.
    for _ <- 1..3, do: cue(ctx, current(ctx))
    refute_received {:asked, _}
    assert %{status: "running", report: "none"} = Table.get(ctx.dtable, id)

    Agent.update(parts, fn _ -> {:ok, %{open: [], ended: nil}} end)
    tick(ctx, 50)

    {:ok, %{taken_by: "result"}} =
      await(fn ->
        row = Table.get(ctx.dtable, id)
        if row.report == "taken", do: {:ok, row}, else: row
      end)
  end

  # An ask that runs out of time holds the settle for as long, so it is not made again soon.
  test "a part that is slow to give no answer is asked again a rest later", ctx do
    runs = fn _name, _ms ->
      tick(ctx, 2_000)
      {:unknown, {:timeout, 2_000}}
    end

    restart(ctx, runs: runs, run_ends: fn _name, _ms -> {:ok, []} end)
    assert {:ok, %{id: id}} = start(ctx, "app", "unit/one")

    {:ok, %{asked: asked, at: at}} =
      await(fn ->
        entry = cue(ctx, current(ctx)).open_work[id]
        if entry && entry.asked, do: {:ok, entry}, else: {:not_yet, entry}
      end)

    assert at - asked == 60_000
  end

  # A caller as MCP's: one process waits on the report, sends what it took, then says how its
  # write went (`settle/2`'s function) and ends.
  defp caller(ctx, key, timeout) do
    test = self()
    mailbox = mailbox(ctx)

    Task.async(fn ->
      took = Mailbox.await(mailbox, "main", key, timeout)
      send(test, {:took, took})

      receive do
        {:settle, nil} -> :ended
        {:settle, said} -> Mailbox.told(mailbox, elem(took, 1).id, said)
      end
    end)
  end

  defp mailbox(ctx), do: Process.get(:mailbox, ctx.mailbox)

  defp start_mailbox(ctx),
    do: start_supervised!(Supervisor.child_spec({Mailbox, ctx.mopts}, id: make_ref()))

  defp mailbox_until(ctx, id, ready?) do
    await(
      fn ->
        cue(ctx, current(ctx))
        row = Mailbox.Table.get(ctx.mtable, id)
        if row && ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end

  defp settle(wait, said) do
    send(wait.pid, {:settle, said})
    Task.await(wait, scaled(5_000))
  end

  defp start(ctx, project, branch),
    do: Delegates.start_delegate(current(ctx), "main", project, branch, "opus", "Review it.")

  defp start_with(ctx, opts),
    do: Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "Go.", opts)

  # The settings file a delegate's launch line names, as the stand-in recorded the line: the
  # delegate's own overlay in its account's framework directory, decoded.
  defp launch_settings(ctx, session_id) do
    {:ok, argv} = await(fn -> if a = HeadlessStandIn.argv(ctx.dir, session_id), do: {:ok, a} end)
    file = argv |> Enum.drop_while(&(&1 != "--settings")) |> Enum.at(1)

    assert file ==
             Path.join(ctx.account.config_dir, "framework/agents/app-unit-one.settings.json")

    JSON.decode!(File.read!(file))
  end

  # A held turn waits on its permission request: answering it lets the turn end.
  defp allow(ctx, id, uuid) do
    %{session_id: sid} = session_row(ctx, Table.get(ctx.dtable, id).name)
    stream_row(ctx, id, &(&1.requests["req-" <> uuid] != nil))
    {:ok, _} = Stream.write(ctx.stream, sid, {:answer, "req-" <> uuid, :allow})
  end

  # A delegate started at effort `low` whose turn is held, so it runs until it is killed.
  defp held_at_low(ctx) do
    hold(ctx)
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start_with(ctx, effort: "low")
    stream_row(ctx, id, &(&1.messages[u].state == :delivered))
    {id, name}
  end

  defp switch(ctx, name, change) do
    %{pid: pid} = session_row(ctx, name)
    opts = [timeout: scaled(5_000)]
    assert {:ok, _} = Sessions.switched(ctx.sessions, name, pid, change, opts)
  end

  defp session_row(ctx, name),
    do: CodingAgentFramework.Sessions.Table.get(ctx.table, "test", name)

  # A call waits in `sessions`' mailbox, not yet taken; nothing else calls it while suspended.
  defp queued(sessions) do
    {:messages, messages} = Process.info(sessions, :messages)
    if Enum.any?(messages, &match?({:"$gen_call", _, _}, &1)), do: {:ok, :queued}
  end

  # A finished interactive delegate of `main` with its report taken, written to the test's own
  # tables as a finished delegate leaves them, its agent row `status`. Answers its row's id.
  defp finished_row(ctx, name, status) do
    agent = %{host: "test", name: name, kind: "delegate", parent: "main", project: "app"}
    agent = Map.merge(agent, %{role: "parent", account: "work", cwd: ctx.dir})
    agent = Map.merge(agent, %{session_id: "sid-" <> name, deadline: 0, socket: name})
    agent_id = Sessions.Table.starting(ctx.table, agent)
    :ok = Sessions.Table.update(ctx.table, agent_id, status: status)

    row = %{host: "test", name: name, branch: "unit/x", model: "opus", brief_uuid: Stream.uuid()}
    id = Table.starting(ctx.dtable, Map.put(row, :deadline, 0))
    :ok = Table.update(ctx.dtable, id, status: "finished", report: "taken", text: "Done.")
    id
  end

  # The same with its brief's turn still under way: no report yet. Its settle's step reads its
  # transcript's text for itself.
  defp running_row(ctx, name) do
    id = finished_row(ctx, name, "running")
    :ok = Table.update(ctx.dtable, id, status: "running", report: "none", text: nil)
    id
  end

  # Sends a state read of `name` while the idle pass holds at the row of `held`, then lets that
  # row go. The read is answered before the pass holds at its next row, so it has come once that
  # hold is announced; one that waited behind the whole pass would not come while the pass
  # holds, and the test's few seconds only cover the caller's wake. A read whose own read of
  # `Stream` ran out on a loaded host (F-344's new-2) was still answered between the rows, and is
  # made again at the next, up to `tries` times.
  defp idle_between(delegates, standin, name, held, tries) do
    task = Task.async(fn -> Delegates.fix_state(delegates, "main", name) end)
    {:ok, _} = await(fn -> queued(delegates) end)
    :ok = __MODULE__.HeldMailbox.release(standin, true)
    assert_receive {:holding_open, next, ^standin}, scaled(@hold)
    assert next != held

    case Task.yield(task, scaled(4_000)) do
      {:ok, {:unknown, {ran_out, _}}} when ran_out in [:timeout, :busy] and tries > 1 ->
        idle_between(delegates, standin, name, next, tries - 1)

      {:ok, answer} ->
        answer

      nil ->
        {:not_answered_while_held, Task.shutdown(task, :brutal_kill)}
    end
  end

  # Calls `call` while the settle holds at a row, then lets that row go: the call is answered
  # before the settle holds at its next row. A call `Stream`'s own bound answered unknown (its
  # read of the delegate's log on a loaded host, F-344's new-2) was still answered between the
  # rows, and is made again at the next one, up to `tries` times. A call that waited behind the
  # whole settle would not answer at all while the settle holds. The call is awaited past its own
  # bound (a stop's 60 s): its reads now take what is left of their 15 s rather than 5 s each
  # (F-355), and a stop's act has 30 s more, so on a loaded host a stop may answer after 40 s.
  defp between(delegates, standin, call, tries) do
    task = Task.async(fn -> call.(delegates) end)
    {:ok, _} = await(fn -> queued(delegates) end)
    :ok = __MODULE__.HeldTranscripts.release(standin, true)
    assert_receive {:holding, ^standin}, scaled(@hold)

    case Task.await(task, scaled(70_000)) do
      {:unknown, {ran_out, _}} when ran_out in [:timeout, :busy] and tries > 1 ->
        between(delegates, standin, call, tries - 1)

      answer ->
        answer
    end
  end

  # Lets the held row go, one at a time, until the task's call is answered: the answer and how
  # many rows were let go first. A row is held until the start's next message is queued, however
  # long `Sessions` takes on a loaded host, so the count is of boundaries and not of time. A call
  # that waited behind the whole settle stays queued, so it would run out of the six rows.
  defp answered_between(task, delegates, standin, rows) do
    :ok = __MODULE__.HeldTranscripts.release(standin, true)

    receive do
      {:holding, ^standin} ->
        case await(fn -> answered_or_queued(task, delegates) end, scaled(@hold)) do
          {:ok, {:answered, {:ok, answer}}} -> {:ok, answer, rows}
          {:ok, {:answered, other}} -> {:not_started, other}
          {:ok, :queued} when rows < 6 -> answered_between(task, delegates, standin, rows + 1)
          {:ok, :queued} -> {:not_answered_while_held, Task.shutdown(task, :brutal_kill)}
        end
    after
      scaled(@hold) -> {:settle_done, Task.await(task, scaled(70_000))}
    end
  end

  # The task's answer, or that a call or the answer of a call waits for `delegates`.
  defp answered_or_queued(task, delegates) do
    case Task.yield(task, 0) do
      {:ok, answer} ->
        {:ok, {:answered, answer}}

      nil ->
        {:messages, messages} = Process.info(delegates, :messages)
        if Enum.any?(messages, &call_or_answer?/1), do: {:ok, :queued}
    end
  end

  defp call_or_answer?({:"$gen_call", _from, _request}), do: true
  defp call_or_answer?({ref, _answer}), do: is_reference(ref)
  defp call_or_answer?(_message), do: false

  # Lets the held row go, one at a time, until row `id` has asked for its seat for row `mid`:
  # how many rows were let go first. An ask that waited for the row's own step, or for the
  # settle's end, would run out of the six rows.
  defp asked_between(ctx, standin, id, mid, rows) do
    :ok = __MODULE__.HeldTranscripts.release(standin, true)

    receive do
      {:holding, ^standin} ->
        case Table.get(ctx.dtable, id) do
          %{asked_for: ^mid} -> {:ok, rows}
          _ when rows < 6 -> asked_between(ctx, standin, id, mid, rows + 1)
          row -> {:not_asked_while_held, row}
        end
    after
      scaled(@hold) -> {:settle_done, Table.get(ctx.dtable, id)}
    end
  end

  # A trace session of the test's own, which tells it of each settle and of each row walked, by
  # the row's id.
  defp trace_settles(pid) do
    session = :trace.session_create(:settles, self(), [])
    row_id = [{[:_, :"$1", :_], [], [{:message, {:map_get, :id, :"$1"}}]}]
    1 = :trace.function(session, {Delegates, :settle, 1}, true, [:local])
    1 = :trace.function(session, {Delegates, :settle_row, 3}, row_id, [:local])
    1 = :trace.process(session, pid, true, [:call, :arity])
    session
  end

  # The settles traced, in order: each as the ids of the rows it walked.
  defp walked(pid, settles) do
    receive do
      {:trace, ^pid, :call, {_, :settle, 1}} ->
        walked(pid, [[] | settles])

      {:trace, ^pid, :call, {_, :settle_row, 3}, id} ->
        [rows | before] = settles
        walked(pid, [[id | rows] | before])
    after
      0 -> Enum.reverse(settles)
    end
  end

  defp ok(nil), do: nil
  defp ok(row), do: {:ok, row}

  # While the file is there, the stand-in's every turn waits on a permission: it runs on.
  defp hold(ctx), do: File.write!(Path.join(ctx.dir, "hold"), "")

  # Ends the delegate's current process by the pid its stand-in recorded (one not in `killed`),
  # waits until dtach has removed its socket and Stream has read the exit, and lets Delegates
  # see it as the embedding app would: Stream's cue comes. Answers the pids killed so far.
  defp kill_delegate(ctx, id, killed) do
    pids = Path.join(ctx.dir, "pids")
    {:ok, pid} = await(fn -> ok(List.first(File.ls!(pids) -- killed)) end)
    kill(pid)
    name = Table.get(ctx.dtable, id).name
    {:ok, _} = await(fn -> if Holder.state(ctx.holder, name) == {:ok, :absent}, do: {:ok, 1} end)
    stream_row(ctx, id, & &1.gone)
    Delegates.cue(current(ctx), %{topic: "stream:test", ids: []})
    [pid | killed]
  end

  # Cues Sessions, then Delegates, as the embedding app's wiring would, until the delegate's row has
  # counted its resume and runs again. Sessions' row says stopped only until the resume starts,
  # so the test waits on Delegates' row, not on that. One cue of Sessions may settle nothing
  # (F-61 new-3; this unit's new-5), so each poll cues again; a read of each after its cue
  # answers once the cue is handled, so cues never pile up ahead of the resume's call.
  defp resumed(ctx, id) do
    name = Table.get(ctx.dtable, id).name

    await(
      fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        Sessions.viewer_argv(ctx.sessions, name)
        cue(ctx, current(ctx))
        row = Table.get(ctx.dtable, id)
        # Without a hold the resumed process can finish before this poll reads its row.
        if row.status in ["running", "finished"] and row.resumes == 1,
          do: {:ok, row},
          else: row
      end,
      scaled(10_000)
    )
  end

  defp rows(ctx), do: Enum.reject(Enum.map(1..50, &Mailbox.Table.get(ctx.mtable, &1)), &is_nil/1)

  # The framework's notice of a queued start's outcome (F-170).
  defp start_notice(ctx),
    do: Enum.find(rows(ctx), &(&1.kind == "notice" and &1.text =~ "queued for a seat"))

  # The framework's notice that delegate `name` has started, by the words every such notice has.
  defp started_notice?(row, name),
    do: row.kind == "notice" and row.text =~ "Your delegate #{name}" and row.text =~ "has started"

  # The framework's notice of the outcome of a start that waited at a usage limit (F-196).
  defp waited_notice(ctx),
    do: Enum.find(rows(ctx), &(&1.kind == "notice" and &1.text =~ "waited for a usage limit"))

  # The account's record of a usage limit `s` seconds from the test's clock, read by `Usage`:
  # its reset in ms.
  defp limit(ctx, s) do
    resets = div(Agent.get(ctx.clock, & &1), 1000) + s
    limit = %{"status" => "rejected", "resetsAt" => resets, "rateLimitType" => "five_hour"}
    fact = %{at: System.os_time(:millisecond), evidence: %{"source" => "test"}, limit: limit}
    {:ok, _} = Usage.take(Keyword.fetch!(ctx.dopts, :usage), "work", fact)
    resets * 1000
  end

  defp get(ctx, id), do: Table.get(ctx.dtable, id)

  # The framework's notices that a delegate is idle with no report.
  defp notices(ctx),
    do: Enum.filter(rows(ctx), &(&1.from_agent == "framework" and &1.kind == "msg"))

  # The framework's notices of a delegate's turns of its own (F-155).
  defp turn_notices(ctx),
    do:
      Enum.filter(
        rows(ctx),
        &(&1.kind == "notice" and String.starts_with?(&1.reply_to, "key:turn:"))
      )

  defp tick(ctx, ms), do: Agent.update(ctx.clock, &(&1 + ms))

  # A delegate in a turn that runs on: its row's id, its name and its process's pid.
  defp retrying(ctx) do
    assert {:ok, %{id: id, name: name}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "retry")

    stream_row(ctx, id, &is_map(&1.retrying))
    %{pid: pid} = session_row(ctx, name)
    {id, name, pid}
  end

  # Leaves half of what was read of row `id`'s event log, and waits until `Stream`'s row says so.
  # Answers the log and what was in it.
  defp cut_log(ctx, id) do
    %{session: sid, offset: offset} = stream_row(ctx, id, & &1.live_seen)
    log = Path.join(Stream.dir(ctx.dir, sid), "events.jsonl")
    whole = File.read!(log)
    File.write!(log, binary_part(whole, 0, div(offset, 2)))
    stream_row(ctx, id, & &1.cuts.open)
    {log, whole}
  end

  # The mark of row `id`'s stall as the settle after a cue reads it.
  defp stall_mark(ctx, id) do
    {:ok, mark} =
      await(fn ->
        case cue(ctx, current(ctx)).idle[id] do
          %{key: {:stall, mark}} -> {:ok, mark}
          other -> {:not_yet, other}
        end
      end)

    mark
  end

  # A delegate under a stall bound whose turn has ended with no report: its row's id and name.
  # The idle bound is past every tick: it only has the idle state kept.
  defp bare(ctx) do
    restart(ctx, stall_bound: @subject_stall_bound, idle_bound: @subject_far_idle_bound)

    assert {:ok, %{id: id, name: name, brief_uuid: u}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "quiet")

    stream_row(ctx, id, &(&1.idle and &1.messages[u].state == :delivered))
    idle_seen(ctx, id)
    {id, name}
  end

  # A delegate idle with no report, sent a message with `opts` (none when nil), read once its
  # idle bound has passed: its row's id.
  defp idle_past_bound(ctx, opts) do
    restart(ctx, idle_bound: @subject_idle_bound)

    assert {:ok, %{id: id, name: name, brief_uuid: u}} =
             Delegates.start_delegate(current(ctx), "main", "app", "unit/one", "opus", "quiet")

    stream_row(ctx, id, &(&1.idle and &1.messages[u].state == :delivered))
    idle_seen(ctx, id)

    if opts,
      do: {:ok, {:queued, _}} = Mailbox.message(ctx.mailbox, "main", name, "Later.", opts)

    tick(ctx, 60_000)
    mailbox_cued(ctx)
    cue(ctx, current(ctx))
    id
  end

  # Delegates reads row `id`, the stall bound passes, and it reads it again: the state it keeps.
  defp stall_read(ctx, id) do
    read = fn ->
      mailbox_cued(ctx)
      state_of(current(ctx)).idle[id]
    end

    read.()
    tick(ctx, 61_000)
    %{key: key} = read.()
    key
  end

  # Cues until Delegates has read row `id`'s idle state: its bound runs from that read.
  # `Mailbox`'s own cue goes too, as its write of a delivered row brings it: a settle before that
  # write read the row busy, and nothing else has it walked again.
  defp idle_seen(ctx, id) do
    {:ok, _} =
      await(fn ->
        mailbox_cued(ctx)
        cue(ctx, current(ctx))
        if state_of(current(ctx)).idle[id], do: {:ok, 1}
      end)
  end

  defp current(ctx), do: Process.get(:delegates, ctx.delegates)

  # F-437: a delegate of `main` whose report was taken by a call and delivered. Answers its row's
  # id and its name.
  defp delivered(ctx, branch \\ "unit/one") do
    assert {:ok, %{id: id, name: name, brief_uuid: u}} = start(ctx, "app", branch)
    wait = caller(ctx, u, 10_000)
    {:ok, _} = cue_until(ctx, id, &(&1.report == "taken"))
    assert_receive {:took, {:ok, _}}, scaled(10_000)
    assert {:ok, :delivered} = settle(wait, :written)
    mailbox_cued(ctx)
    {id, name}
  end

  # Cues until Delegates has read row `id` quiet (F-437): its bound runs from that read, whose
  # time it answers. `Mailbox`'s own cue goes too, as its write of the delivered row brings it.
  defp quiet_seen(ctx, id) do
    {:ok, since} =
      await(fn ->
        mailbox_cued(ctx)
        cue(ctx, current(ctx))
        if entry = state_of(current(ctx)).quiet[id], do: {:ok, entry.since}
      end)

    since
  end

  # Waits for agent `name`'s row to be `ended`, with no cue from the test.
  # A delegate stopped after its report, its row `finished` and its agent row `ended` (F-461).
  # `Stream`'s row is read until it says the process is gone: the agent row may say `ended`
  # before `Stream`'s next read folds the exit, and a fix's state read before that read, then
  # compared after it, is refused `{:moved, now}` (F-592).
  defp stopped_and_ended(ctx) do
    {id, name} = delivered(ctx)
    stream_row(ctx, id, & &1.idle)
    {:ok, state} = Delegates.fix_state(current(ctx), "main", name)
    assert {:ok, :stopped} = Delegates.fix(current(ctx), "main", name, :end, state)
    ended(ctx, name)
    stream_row(ctx, id, & &1.gone)
    assert %{status: "finished"} = Table.get(ctx.dtable, id)
    {id, name}
  end

  defp ended(ctx, name) do
    {:ok, _} =
      await(fn ->
        case session_row(ctx, name) do
          %{status: "ended"} = row -> {:ok, row}
          _ -> :none
        end
      end)
  end

  # Delegates' own end of row `id` as it holds it now (F-437).
  defp retried(ctx, id), do: state_of(current(ctx)).quiet[id]

  defp ends(acts), do: Enum.filter(own_acts(acts), &(&1.act == "end"))

  # A delegate past its quiet bound, its own end claimed in `Acts` and its stop held (F-952).
  defp own_end_held(ctx) do
    standin = start_supervised!({__MODULE__.PassedStop, {ctx.sessions, self()}})
    acts = acts(ctx)
    restart(ctx, sessions: standin, acts: acts.pid)
    {id, name} = delivered(ctx)
    quiet_seen(ctx, id)
    tick(ctx, 600_000)
    cue(ctx, current(ctx))
    assert_receive {:stop_held, ^name}, scaled(10_000)
    assert [%{status: "claimed"}] = ends(acts)
    {standin, acts, name}
  end

  # `Delegates` starts again under its own end's stop, whose claim it closes as cut.
  defp restarted(ctx, standin, acts, name) do
    restart(ctx, sessions: standin, acts: acts.pid)
    quiet_seen(ctx, Table.latest_of(ctx.dtable, "test", name).id)
    assert [%{status: "interrupted"}] = ends(acts)
  end

  # The failed end is told back to `Delegates`, which keeps when it tries again, and its own cue
  # was served: the settle after it left the entry as it is. Answers that time.
  defp noted(ctx, id) do
    {:ok, retry} =
      await(
        fn ->
          case retried(ctx, id) do
            %{stopped: false, retry: at} when is_integer(at) -> {:ok, at}
            entry -> {:not_yet, entry}
          end
        end,
        scaled(10_000)
      )

    # The own cue follows in the same task: `cue/2` waits for the settle that serves both.
    state_of(current(ctx))
    retry
  end

  # The first end is settled unknown.
  defp first_unknown(acts, why) do
    {:ok, _} = await(fn -> settled_ends(acts, 1) end, scaled(30_000))
    assert [%{outcome: "unknown", reason: reason} | _] = ends(acts)
    assert reason =~ why
  end

  defp settled_ends(acts, n) do
    rows = ends(acts)
    if Enum.count(rows, &(&1.status == "settled")) >= n, do: {:ok, rows}, else: rows
  end

  # A later try ends the delegate: no try before it did, and its process took one end.
  defp ended_again(ctx, acts, name) do
    noted(ctx, Table.latest_of(ctx.dtable, "test", name).id)
    tick(ctx, 60_000)
    cue(ctx, current(ctx))
    ended(ctx, name)
    verified = fn -> if match?(%{outcome: "verified"}, List.last(ends(acts))), do: {:ok, 1} end
    {:ok, _} = await(verified)
    assert [%{outcome: "unknown", state: nil} | _] = rows = ends(acts)
    assert Enum.count(rows, &(&1.outcome == "verified")) == 1
    assert ends_taken(ctx) == 1
  end

  defp ends_taken(ctx), do: Enum.count(HeadlessStandIn.taken(ctx.dir), &(&1 == "end"))

  # The delegate's process, which this test started, does not run until the function answered
  # is called or the test ends: it reads no `end_session`, and lives.
  defp frozen(ctx, name) do
    %{pid: pid, proc_start: start} = session_row(ctx, name)
    procs = state_of(ctx.sessions).procs
    thaw = fn -> Holder.Process.signal(procs, %{pid: pid, start: start}, "CONT") end
    on_exit(thaw)
    {:ok, :sent} = Holder.Process.signal(procs, %{pid: pid, start: start}, "STOP")
    thaw
  end

  defp ending(ctx, name) do
    if match?({:ok, %{ending: true}}, Delegates.fix_state(current(ctx), "main", name)),
      do: {:ok, 1}
  end

  # `Sessions` dies under the stop, whose answer is then unknown, and starts again.
  defp sessions_again(ctx, standin, acts) do
    Process.exit(ctx.sessions, :kill)
    first_unknown(acts, "killed")
    child = Supervisor.child_spec({Sessions, ctx.opts}, id: make_ref(), restart: :temporary)
    sessions = start_supervised!(child)
    :ok = __MODULE__.PassedStop.to(standin, sessions)
    sessions
  end

  defp session_status(ctx, name, status) do
    row = session_row(ctx, name)
    if row.status == status, do: {:ok, row}, else: Map.take(row, [:status, :reason])
  end

  # An `Acts` in this test's directory, given to a Delegates started again with it.
  defp with_acts(ctx) do
    acts = acts(ctx)
    restart(ctx, acts: acts.pid)
    acts
  end

  defp acts(ctx) do
    path = Path.join(ctx.dir, "acts.db")
    # The clock `Delegates` has: an own end's claim carries a deadline on it (F-842).
    spec = {Acts, db: path, start_id: "s1", host: "test", instance: "t", clock: ctx.dopts[:clock]}
    pid = start_supervised!(spec)
    {:ok, db} = Acts.Table.open(path)
    %{pid: pid, db: db}
  end

  defp own_acts(%{db: db}), do: Acts.Table.select(db, "actor = 'delegates:test'", [])

  # F-209: two prepared accounts, `work` and `side`, and the app's flag on the accounts an
  # Agent holds, read at each check after the framework's own (prepared). Delegates starts again
  # with both. Answers the Agent.
  defp two_accounts(ctx, flagged, more \\ []) do
    two = two(ctx)
    {:ok, _} = Accounts.prepare(two, "side", %{})
    flags = start_supervised!({Agent, fn -> flagged end}, id: make_ref())

    usable = fn name ->
      with {:ok, account} <- Accounts.ready(two, name) do
        if name in Agent.get(flags, & &1),
          do: {:refused, {:app, "flagged #{name}"}},
          else: {:ok, account}
      end
    end

    restart(ctx, [accounts: two, usable: usable] ++ more)
    flags
  end

  # Delegates starts again with `kept:` what the answered Agent holds (F-1074).
  defp keeping(ctx, answer, more \\ []) do
    kept = start_supervised!({Agent, fn -> answer end}, id: make_ref())
    restart(ctx, [kept: fn -> Agent.get(kept, & &1) end] ++ more)
    kept
  end

  # Delegates over `work`, `side` and `spare`, with a `Usage` that knows all three. The app flags
  # the last two, so a start runs on `work`; a test then says who is flagged.
  defp three_accounts(ctx) do
    {:ok, three} = Accounts.new(Path.join(ctx.dir, "home"), ["work", "side", "spare"])
    for name <- ["side", "spare"], do: {:ok, _} = Accounts.prepare(three, name, %{})
    usage = {Usage, accounts: three, host: "test", db: Path.join(ctx.dir, "caf.db")}
    usage = start_supervised!(usage, id: make_ref())
    {:ok, _} = Usage.read(usage)
    flags = start_supervised!({Agent, fn -> ["side", "spare"] end}, id: make_ref())

    usable = fn name ->
      if name in Agent.get(flags, & &1),
        do: {:refused, {:app, "flagged #{name}"}},
        else: Accounts.ready(three, name)
    end

    restart(ctx, accounts: three, usage: usage, usable: usable)
    {flags, usage}
  end

  # The delegate on `work`, its conversation written, is killed, and the app flags `work` alone.
  defp lose_flagged(ctx, flags, id, name) do
    %{session_id: sid, cwd: cwd} = Agents.get(ctx.agents, name)
    conversation(ctx, "work", cwd, sid)
    kill_delegate(ctx, id, [])
    Agent.update(flags, fn _ -> ["work"] end)
  end

  # `account`'s record of a full window of one model family, a day long.
  defp model_full(ctx, usage, account, family) do
    resets = div(Agent.get(ctx.clock, & &1), 1000) + 86_400
    window = "seven_day_" <> family
    limit = %{"status" => "rejected", "resetsAt" => resets, "rateLimitType" => window}
    fact = %{at: System.os_time(:millisecond), evidence: %{"source" => "test"}, limit: limit}
    {:ok, _} = Usage.take(usage, account, fact)
  end

  defp two(ctx) do
    {:ok, two} = Accounts.new(Path.join(ctx.dir, "home"), ["work", "side"])
    two
  end

  defp side_dir(ctx) do
    {:ok, dir} = Accounts.config_dir(two(ctx), "side")
    dir
  end

  # The conversation so far in `account`'s config directory: a user line with no reply after it.
  defp conversation(ctx, account, cwd, sid) do
    {:ok, dir} = Accounts.config_dir(Keyword.fetch!(ctx.dopts, :accounts), account)
    {:ok, path} = Transcripts.path(dir, cwd, sid)
    File.mkdir_p!(Path.dirname(path))
    user = %{"type" => "user", "message" => %{"content" => "Go."}}
    File.write!(path, [JSON.encode!(user), "\n"])
    path
  end

  # Cues Sessions, then Delegates, until row `id` satisfies `ready?`: a kill's row decides only
  # once Sessions' row of the killed process has ended.
  defp settled(ctx, id, ready?) do
    name = Table.get(ctx.dtable, id).name

    await(
      fn ->
        Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
        Sessions.viewer_argv(ctx.sessions, name)
        cue(ctx, current(ctx))
        row = Table.get(ctx.dtable, id)
        if ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end

  # A start whose call `Sessions` answers `{:unknown, :deadline}`: the store is held from the
  # check, the clock moved past both deadlines, then the store is let go. `overdue/1` also
  # sends `Sessions` its own `:deadline` settle, which waits on the held store and would run at
  # the let-go. So `Sessions` is suspended from before the let-go until `Stream` read the init,
  # and `order` decides whether Delegates' settle reads the agent row still starting.
  defp late_start(ctx, order) do
    Process.exit(ctx.sessions, :kill)
    opts = Keyword.put(ctx.opts, :look, 600_000)
    child = Supervisor.child_spec({Sessions, opts}, id: make_ref(), restart: :temporary)
    sessions = start_supervised!(child)
    launch = ctx.dopts[:launch]
    {claude, gate} = SessionsSetup.gated(ctx, launch[:claude])
    delegates = restart(ctx, sessions: sessions, launch: Keyword.put(launch, :claude, claude))
    ctx = %{ctx | sessions: sessions}
    name = "app-unit-one"

    # The task has its own process dictionary, so `current/1` there would name the old one.
    start = Task.async(fn -> start(%{ctx | delegates: delegates}, "app", "unit/one") end)
    assert {:ok, %{deadline: by}} = await(fn -> held_start(sessions, name) end, scaled(20_000))
    [%{id: id, deadline: deadline}] = Table.latest(ctx.dtable, "test")
    assert by < deadline

    assert {:ok, held} = await(fn -> Store.hold(Path.join(ctx.dir, "caf.db")) end, scaled(10_000))
    write_pipe!(gate, "")
    tick(ctx, deadline - Agent.get(ctx.clock, & &1))
    assert {:ok, _} = await(fn -> owed_check(sessions, name) end, scaled(20_000))
    send(sessions, :look)
    refute Map.has_key?(:sys.get_state(sessions, scaled(20_000)).pending, name)
    # Taken after that `:deadline`, which the held store made owed.
    :ok = :sys.suspend(sessions, 20_000)

    # Delegates takes the answer once its write goes in; it calls `Sessions` for none of this.
    :ok = Store.let_go(held)
    assert {:unknown, :deadline} = Task.await(start, scaled(30_000))
    %{session_id: sid, started_at: started} = session_row(ctx, name)
    %{brief_uuid: u} = Table.get(ctx.dtable, id)
    # Read before Sessions' settle: a row past its deadline with no init read is an orphan.
    SessionsSetup.stream_until(ctx, sid, &(&1.session_id == sid), scaled(20_000))

    if order == :before do
      cue(ctx, current(ctx))
      assert %{status: "starting"} = session_row(ctx, name)
      assert %{status: "starting"} = Table.get(ctx.dtable, id)
    end

    :ok = :sys.resume(sessions, 20_000)
    assert {:ok, _} = await(fn -> running_by_sessions(ctx, name) end, scaled(20_000))
    assert {:ok, _} = cue_until(ctx, id, &(&1.status in ~w(running finished)))
    assert {:ok, %{report: "taken"}} = cue_until(ctx, id, &(&1.status == "finished"))
    assert {:ok, %{kind: "reply", from: ^name, to: "main"}} = Mailbox.answer_to(ctx.mailbox, u)
    # One call, one process: the brief went in once, and the agent row is the first call's.
    assert HeadlessStandIn.taken(ctx.dir) == ["message #{u}"]
    assert %{status: "running", started_at: ^started} = session_row(ctx, name)
  end

  # The start's process is held: its call waits for the check.
  defp held_start(sessions, name) do
    case :sys.get_state(sessions, scaled(20_000)).pending[name] do
      %{kind: :start, first: _} = pending -> {:ok, pending}
      _ -> nil
    end
  end

  defp owed_check(sessions, name),
    do: if({:check, name} in :sys.get_state(sessions, scaled(20_000)).owed, do: {:ok, :owed})

  # Sessions' owed `:deadline` settle, sent again by a look, and a stream cue's settle.
  defp running_by_sessions(ctx, name) do
    send(ctx.sessions, :look)
    Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
    :sys.get_state(ctx.sessions, scaled(20_000))
    row = session_row(ctx, name)
    if row.status == "running", do: {:ok, row}, else: row
  end

  # F-511: `main`'s start of `app-unit-one`, its call to Sessions held before Sessions writes
  # its agent row. Answers the stand-in and the start's task.
  defp start_held(ctx) do
    standin = start_supervised!({__MODULE__.HeldStart, {ctx.sessions, self()}})
    delegates = restart(ctx, sessions: standin)

    first =
      Task.async(fn ->
        Delegates.start_delegate(delegates, "main", "app", "unit/one", "opus", "Review it.")
      end)

    assert_receive {:start_held, "app-unit-one"}, scaled(10_000)
    assert session_row(ctx, "app-unit-one") == nil
    {standin, first}
  end

  # The capture holds every process's lines, and the other files' tests run a `Delegates` of
  # their own at the same time, so a test that counts lines or refuses one reads only its own's.
  defp own_log(fun),
    do:
      CodingAgentFramework.TestLog.with_log(
        [format: "$metadata$message\n", metadata: [:pid]],
        fun
      )

  defp own(log, delegates) do
    from = "pid=#{:erlang.pid_to_list(delegates)} "
    log |> String.split("\n") |> Enum.filter(&(&1 =~ from)) |> Enum.join("\n")
  end

  defp restart(ctx, more \\ []) do
    if Process.alive?(current(ctx)), do: Process.exit(current(ctx), :kill)
    opts = ctx.dopts |> Keyword.put(:mailbox, mailbox(ctx)) |> Keyword.merge(more)
    child = Supervisor.child_spec({Delegates, opts}, id: make_ref(), restart: :temporary)
    delegates = start_supervised!(child)
    Process.put(:delegates, delegates)
    delegates
  end

  # Reads Stream, then cues Mailbox and Delegates as the embedding app's wiring would; a call
  # after each cast answers once it is handled.
  defp cue(ctx, delegates) do
    {:ok, _} = Stream.read(ctx.stream)
    cued(mailbox(ctx), %{topic: "stream:test", ids: []})
    Delegates.cue(delegates, %{topic: "stream:test", ids: []})
    state_of(delegates)
  end

  # From here each start is given a SessionStart hook, and its process runs none and ends its turn
  # logged out, as Claude Code 2.1.354 was recorded to with `--bare`.
  defp hooks_off(ctx) do
    hooks = %{SessionStart: [%{hooks: [%{type: "command", command: "true"}]}]}
    File.write!(ctx.account.settings.delegate, JSON.encode!(%{hooks: hooks}))
    File.write!(Path.join(ctx.dir, "init_fields"), ~s(,"claude_code_version":"2.1.354"))
    File.write!(Path.join(ctx.dir, "logged_out"), "logged_out")
  end

  # An app's `logged_out:` that tells the test of each account it is asked to mark.
  defp told_lost do
    me = self()

    fn account, why ->
      send(me, {:lost, account, why})
      :ok
    end
  end

  defp ended_agent(ctx, name) do
    Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
    cue(ctx, current(ctx))
    row = session_row(ctx, name)
    if row.status == "ended", do: {:ok, row}, else: {:not_yet, row}
  end

  # The fix state of delegate `name` once its process is gone and its agent row free. Sessions
  # settles the row on a stream cue, as the tree cues it; a read answers once that is handled.
  defp freed(ctx, name) do
    Sessions.cue(ctx.sessions, %{topic: "stream:test", ids: []})
    Sessions.viewer_argv(ctx.sessions, name)
    cue(ctx, current(ctx))

    case Delegates.fix_state(current(ctx), "main", name) do
      {:ok, %{ended: true} = state} -> {:ok, state}
      other -> {:not_yet, other}
    end
  end

  # Reads Stream and cues Delegates until its row satisfies `ready?`.
  defp cue_until(ctx, id, ready?) do
    await(
      fn ->
        cue(ctx, current(ctx))
        row = Table.get(ctx.dtable, id)
        if row && ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end

  defp row_when(ctx, id, ready?) do
    await(
      fn ->
        row = Table.get(ctx.dtable, id)
        if row && ready?.(row), do: {:ok, row}, else: row
      end,
      scaled(10_000)
    )
  end

  defp stream_row(ctx, id, ok?) do
    %{session_id: sid} = session_row(ctx, Table.get(ctx.dtable, id).name)

    {:ok, row} =
      await(
        fn ->
          # Mailbox is cued too: the brief and the word to go on are its rows.
          {:ok, _} = Stream.read(ctx.stream)
          cued(mailbox(ctx), %{topic: "stream:test", ids: []})
          {:ok, %{rows: rows}} = Stream.rows(ctx.stream)
          row = Enum.find(rows, &(&1.session == sid))
          if row && safe(ok?, row), do: {:ok, row}, else: row
        end,
        scaled(10_000)
      )

    row
  end

  defp safe(ok?, row) do
    ok?.(row) == true
  rescue
    _ -> false
  end

  defp git!(ctx, args) do
    {out, status} =
      System.cmd(program!(:env), ["-i", "HOME=#{ctx.dir}", program!(:git) | args],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("git #{inspect(args)}: #{out}")
    out
  end

  # A cue's pass reads in a task and applies its answer after later calls have answered
  # (F-289), so no call after the cue shows its effect. The cue is handled once the Mailbox
  # runs no pass: a cue that came during one starts the next before this one ends.
  defp cued(mailbox, cue) do
    Mailbox.cue(mailbox, cue)
    {:ok, _} = await(fn -> if passed?(mailbox), do: {:ok, :passed} end, scaled(10_000))
  end

  # A Mailbox the test stopped or restarted runs no pass of this cue: its successor settles on
  # its own start.
  defp passed?(mailbox) do
    state_of(mailbox).pass == nil
  catch
    :exit, {:noproc, _} -> true
  end

  # F-860 (`CueMerge.tla`): the `:seats` queued before a seat pass are that one pass, and it reads
  # the rows Mailbox stored by the last cue. A call trace on the process counts its passes.
  test "a thousand queued seat cues are one pass, which asks for the last cue's seat", ctx do
    ctx = with_seats(ctx, 2)
    one = finished(ctx, "unit/one")
    %{name: name} = Table.get(ctx.dtable, one)
    delegates = restart(ctx, scheduler: ctx.scheduler)
    # The start's own pass, and any read queued behind it.
    state_of(delegates)
    state_of(delegates)
    :erlang.trace_pattern({Delegates, :seats, 1}, true, [:local])
    on_exit(fn -> :erlang.trace_pattern({Delegates, :seats, 1}, false, [:local]) end)
    1 = :erlang.trace(delegates, true, [:call])

    :sys.suspend(delegates)
    for _ <- 1..999, do: GenServer.cast(delegates, :seats)
    {:ok, {:queued, mid}} = Mailbox.message(mailbox(ctx), "main", name, "Again.")
    GenServer.cast(delegates, :seats)
    :sys.resume(delegates)
    state_of(delegates)

    :erlang.trace(delegates, false, [:call])
    ref = :erlang.trace_delivered(delegates)
    assert_receive {:trace_delivered, ^delegates, ^ref}, scaled(5_000)
    assert seat_passes(0) == 1
    assert %{asked_for: ^mid} = Table.get(ctx.dtable, one)
  end

  # F-860: the `:seats` cue is taken, so a pass a busy store skipped is brought again by a
  # bounded timer (`again_after:`), with no cue. The pass's write of the seat's ask meets the
  # held store.
  test "a seat pass a busy store skipped is passed again by a timer, with no cue", ctx do
    ctx = with_seats(ctx, 2)
    one = finished(ctx, "unit/one")
    %{name: name} = Table.get(ctx.dtable, one)
    delegates = restart(ctx, scheduler: ctx.scheduler, again_after: 50)
    state_of(delegates)
    state_of(delegates)
    {:ok, {:queued, mid}} = Mailbox.message(mailbox(ctx), "main", name, "Again.")
    {:ok, held} = await(fn -> Store.hold(ctx.dopts[:db]) end, scaled(10_000))

    CodingAgentFramework.TestLog.capture_log(fn ->
      GenServer.cast(delegates, :seats)

      assert {:ok, _} =
               await(
                 fn ->
                   case :sys.get_state(delegates, scaled(10_000)) do
                     %{busy: %{streak: n}} when n >= 1 -> {:ok, n}
                     other -> {:not_yet, Map.get(other, :busy)}
                   end
                 end,
                 scaled(20_000)
               )
    end)

    :ok = CodingAgentFramework.Store.let_go(held)
    {:ok, _} = await(fn -> {:ok, Table.get(ctx.dtable, one)} end, &(&1.asked_for == mid))
  end

  defp work_state(work, key), do: work |> Work.states([key]) |> Map.fetch!(key)

  defp seat_passes(n) do
    receive do
      {:trace, _, :call, {Delegates, :seats, _}} -> seat_passes(n + 1)
    after
      0 -> n
    end
  end
end
