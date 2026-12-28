defmodule CodingAgentFramework.Link.Reads do
  @moduledoc """
  Questions over a link (F-891, unit 8f; `model/tla/LinkRead.tla`): one question with one answer, on
  the connection that is open. Neither side stores it, and it is never sent again. Each side of a
  link has one of these, beside its `CodingAgentFramework.Link` or `CodingAgentFramework.Link.Node`,
  which only passes the lines on. So a slow read holds up no order and no fact.

      {:ok, reads} = Link.Reads.start_link(link: link, answers: %{"rule" => &decide/1})
      {:ok, reads} = Link.Reads.start_link(link: node, asks: %{"rule" => %{places: 8, wait: true}})
      {:ok, %{"word" => "pass"}} = Link.Reads.ask(reads, "rule", %{"tool_name" => "Bash"}, 4_500)

  Options:

  - `link:`, the side's process, which runs. Their supervisor starts this one again with it.
  - `asks:`, by kind, what this side may ask: `places:`, how many questions of the kind may be sent
    and not yet over, and `wait:`. With `wait: true` a question waits for the link and for a free
    place, within its own bound. Otherwise it is refused at once. No kind takes another's places.
  - `answers:`, by kind, what this side answers: `fun.(of)` gives `{:ok, map}` or `{:refused, map}`,
    in a process of its own, which is ended once the asker waits no more or the link is cut.

  **An older other side** does not know these lines, and would cut the link at one. So each hello
  names the kinds that its side answers, and no other kind is asked.

  **What is held** can be a call's input. It is in no log line, no refusal and no crash report.
  """

  use GenServer

  alias CodingAgentFramework.Link.Wire
  alias CodingAgentFramework.Store.Hushed

  # An answer shares its line with the rows, so a long one holds them up.
  @longest 262_144
  # What a question's own timer needs to end it before the call gives up.
  @margin 1_000
  # The other side says how long it waits. No question needs longer than a hook has.
  @work 10_000

  @type answer ::
          {:ok, map}
          | {:refused,
             :unknown_read
             | :no_link
             | :busy
             | {:too_large, pos_integer, pos_integer}
             | {:said, map}
             | :no_reads}
          | {:unknown, :cut | {:timeout, pos_integer} | {:exit, atom}}

  @doc "Starts the part of one side, whose link runs."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The longest question or answer, in bytes."
  @spec longest() :: pos_integer
  def longest, do: @longest

  @doc """
  Asks the other side, and waits at most `within` ms for its word.

  - `{:refused, {:said, map}}`: the other side's own refusal, as `%{"read" => "failed"}`.
  - Any other refusal: nothing was sent. `:no_link` and `:busy` come at once, or at the end of
    `within` for a kind that waits; `:unknown_read` when a side does not know the kind.
  - `{:unknown, _}`: it was sent, and the link was cut or the time passed.
  """
  @spec ask(GenServer.server(), String.t(), map, pos_integer) :: answer
  def ask(reads, kind, of, within) when is_map(of) and is_integer(within) and within > 0 do
    # Here, so that a map that is no JSON raises at the caller.
    size = byte_size(JSON.encode!(of))

    if size > @longest,
      do: {:refused, {:too_large, size, @longest}},
      else: call(reads, {:ask, kind, of, within}, within + @margin)
  end

  defp call(reads, request, timeout) do
    GenServer.call(reads, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_reads}
    :exit, {:timeout, _} -> {:unknown, {:timeout, timeout}}
    :exit, {reason, _} -> {:unknown, {:exit, Hushed.tag(reason)}}
  end

  @impl true
  def init(opts) do
    link = Keyword.fetch!(opts, :link)
    answers = Keyword.get(opts, :answers, %{})

    {:ok, tasks} = Task.Supervisor.start_link()

    # No call: a side that waits for a busy store would fail this start, and with it the host's.
    # It answers with its first `:link_now`.
    send(link, {:reads, self(), Map.keys(answers)})
    s = %{link: link, now: :down, asks: Keyword.get(opts, :asks, %{}), answers: answers}

    # A name that no process before this one gave: an answer to one of its questions may still come.
    name = Base.encode16(:crypto.strong_rand_bytes(8))
    {:ok, Map.merge(s, %{name: name, next: 1, open: %{}, tasks: tasks, work: %{}})}
  end

  @impl true
  def handle_call(request, from, s), do: Hushed.run(fn -> asked(request, from, s) end)

  @impl true
  def handle_info(message, s), do: Hushed.run(fn -> info(message, s) end)

  defp asked({:ask, kind, of, within}, from, s) do
    case may(s, kind) do
      {:refused, _} = no ->
        {:reply, no, s}

      :ok ->
        timer = :erlang.start_timer(within, self(), {:ask, s.next})
        q = %{kind: kind, of: of, from: from, within: within, timer: timer, sent: false}
        {:noreply, pump(%{s | open: Map.put(s.open, s.next, q), next: s.next + 1})}
    end
  end

  defp may(%{asks: asks} = s, kind) do
    case {asks[kind], s.now} do
      {nil, _} -> {:refused, :unknown_read}
      {%{wait: true}, :down} -> :ok
      {_, :down} -> {:refused, :no_link}
      {ask, {:up, _, theirs}} -> may(s, kind, ask, kind in theirs)
    end
  end

  defp may(_s, _kind, _ask, false), do: {:refused, :unknown_read}
  defp may(_s, _kind, %{wait: true}, true), do: :ok
  defp may(s, kind, ask, true), do: if(free?(s, kind, ask), do: :ok, else: {:refused, :busy})

  defp free?(s, kind, ask), do: Enum.count(s.open, &sent?(&1, kind)) < ask.places
  defp sent?({_, q}, kind), do: q.sent and q.kind == kind

  # LinkRead.tla's Send: the oldest first, each kind in its own places.
  defp pump(%{now: :down} = s), do: s

  defp pump(%{now: {:up, _, theirs}} = s) do
    waiting = for {n, %{sent: false}} <- s.open, do: n

    Enum.reduce(Enum.sort(waiting), s, fn n, s ->
      q = s.open[n]

      cond do
        q.kind not in theirs -> over(s, n, {:refused, :unknown_read})
        free?(s, q.kind, s.asks[q.kind]) -> put(s, n, q, :erlang.read_timer(q.timer))
        true -> s
      end
    end)
  end

  # Its time is over, and the timer's message is here.
  defp put(s, _n, _q, left) when left in [false, 0], do: s

  defp put(s, n, q, left) do
    say(s, Wire.encode({:q, ref(s, n), q.kind, q.of, left}))
    %{s | open: Map.put(s.open, n, %{q | sent: true, of: nil})}
  end

  defp ref(s, n), do: "#{s.name}-#{n}"

  # The side drops it when the hello is not its own any more.
  defp say(%{now: {:up, hello, _}} = s, line), do: send(s.link, {:read_out, hello, line})

  defp over(s, n, answer) do
    {q, open} = Map.pop!(s.open, n)
    :erlang.cancel_timer(q.timer)
    GenServer.reply(q.from, answer)
    %{s | open: open}
  end

  # Another connection, or none. What was sent on the one before has no answer any more.
  defp info({:link_now, link, now}, %{link: link} = s) do
    s = Enum.reduce(for({n, %{sent: true}} <- s.open, do: n), s, &over(&2, &1, {:unknown, :cut}))
    s = Enum.reduce(Map.keys(s.work), s, &stop(&2, &1))
    {:noreply, pump(%{s | now: now})}
  end

  defp info({:link_line, hello, line}, %{now: {:up, hello, _}} = s),
    do: {:noreply, line(s, line)}

  defp info({:timeout, timer, {:ask, n}}, s) do
    case s.open[n] do
      %{timer: ^timer, sent: true} = q ->
        {:noreply, end_of(s, n, {:unknown, {:timeout, q.within}})}

      %{timer: ^timer} ->
        {:noreply, end_of(s, n, {:refused, why(s)})}

      _ ->
        {:noreply, s}
    end
  end

  # LinkRead.tla's Stop: nobody waits for it any more.
  defp info({:timeout, _, {:work, task}}, s), do: {:noreply, stop(s, task)}

  defp info({task, line}, s) when is_map_key(s.work, task) do
    Process.demonitor(task, [:flush])
    say(s, line)
    {:noreply, done(s, task)}
  end

  defp info({:DOWN, task, :process, _, _}, s) when is_map_key(s.work, task) do
    say(s, no(s.work[task].ref, %{read: "failed"}))
    {:noreply, done(s, task)}
  end

  # A line of another connection, or of a task that was ended.
  defp info(_, s), do: {:noreply, s}

  defp end_of(s, n, answer), do: s |> over(n, answer) |> pump()

  defp why(%{now: :down}), do: :no_link
  defp why(_), do: :busy

  defp line(s, {:a, ref, answer}) do
    case Enum.find(s.open, fn {n, q} -> q.sent and ref(s, n) == ref end) do
      {n, _} -> end_of(s, n, if(elem(answer, 0) == :ok, do: answer, else: said(answer)))
      # It ended, or a process before this one asked it.
      nil -> s
    end
  end

  defp line(s, {:q, ref, kind, of, left}) do
    case s.answers[kind] do
      nil ->
        say(s, no(ref, %{read: "unknown_read"}))
        s

      fun ->
        task =
          Task.Supervisor.async_nolink(s.tasks, fn ->
            Hushed.run(fn -> word(ref, fun.(of)) end)
          end)

        timer = :erlang.start_timer(min(left, @work), self(), {:work, task.ref})
        %{s | work: Map.put(s.work, task.ref, %{ref: ref, pid: task.pid, timer: timer})}
    end
  end

  defp said({:refused, map}), do: {:refused, {:said, map}}

  # In the task, so a word that is no JSON ends that alone.
  defp word(ref, {word, %{}} = answer) when word in [:ok, :refused] do
    line = Wire.encode({:a, ref, answer})
    size = byte_size(line)
    if size > @longest, do: no(ref, %{read: "too_large", size: size, bound: @longest}), else: line
  end

  defp no(ref, why), do: Wire.encode({:a, ref, {:refused, why}})

  defp stop(s, task) do
    case s.work[task] do
      nil ->
        s

      %{pid: pid} ->
        Process.demonitor(task, [:flush])
        Process.exit(pid, :kill)
        done(s, task)
    end
  end

  defp done(s, task) do
    {%{timer: timer}, work} = Map.pop!(s.work, task)
    :erlang.cancel_timer(timer)
    %{s | work: work}
  end

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:message, message} -> {:message, Hushed.tag(message)}
      {:state, %{} = state} -> {:state, Map.drop(state, [:open])}
      {:log, _} -> {:log, []}
      other -> other
    end)
  end
end
