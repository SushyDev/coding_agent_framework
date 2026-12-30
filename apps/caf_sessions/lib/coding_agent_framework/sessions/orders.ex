defmodule CodingAgentFramework.Sessions.Orders do
  @moduledoc """
  What a node does next for one agent, from the orders of the instance and what its own rows say.
  Pure (F-891; `model/tla/StartLink.tla` and `StreamLink.tla`). `Sessions.Node` reads the rows,
  makes the act, and writes the outcome.

  `read/1` checks an order's body, `next/3` says the next step, and `answered/4` says what an
  act's answer settles. An order has one outcome: `:done`, when the evidence says so; `:refused`,
  when it surely did not happen and never will; `:unknown`, for neither.

  An agent's orders go one at a time, in the order of their numbers. A message leaves the line
  once a claim took its line (`:handed`), so an end behind it does not wait for its turn. An end
  `now` passes the messages before it: each that did not go in is taken back or refused.

  A message that has its outcome and still reads undelivered keeps every other one out of the
  session. `Stream` is told to pass over it (`{:word, uuid}`) before anything else of the agent goes
  on (`model/tla/PassedOver.tla`).

  A `now` order is a message that may also go in before the turn's end, by the answer to a tool call's
  hook (`model/tla/HostNow.tla`). `hookable/4` says which ones a hook may take. Such an order is
  `:hooked` until the hook's end is known (`words` of the view) or its deadline comes. No line of it is
  written meanwhile. With no tool call it goes in as any message does.

  An `interrupt` passes the messages before it, and takes none back (`model/tla/HostInterrupt.tla`). `Stream`
  looks and writes in one step, and the fold says what came of it. The orders behind it go on meanwhile,
  except another interrupt.

  An act is marked in the node's store before it is made: `state` is `:begun`, `:handed`, `:hooked` or
  `:settled`, `boot` names the boot it began under, and `deadline` is wall-clock ms.

  The view of the agent:

  - `row`: its row in `agents`, or nil. `start_order` is the key (`key/2`) of the start that made
    it, so a row of an earlier run settles no other start;
  - `fold`: the fold of the row's session in `Stream`, or nil;
  - `unreadable`: whether it is nil since the stored one can't be read (F-978). What became of a
    message whose act began is then unknown, never that it did not go in;
  - `ran`: whether the record of a process is newer than the row;
  - `boot` and `now`: this boot's id and the wall-clock time;
  - `commit` and `store`: the node's build, and the id of its store;
  - `runs_with`: nil, or what its app says that an instance must have the same (`Link.Node`). A start's `commit`
    names the one or the other, whichever its instance compared, so the node takes both;
  - optionally `words`: by number, how the hook that has an order ended. `:delivered` is written,
    `:back` surely not, and `:unknown` neither.

      iex> alias CodingAgentFramework.Sessions.Orders
      iex> view = %{row: nil, fold: nil, ran: false, boot: "b", now: 0, commit: "c", runs_with: nil, store: "5f"}
      iex> Orders.next([%{n: 1, kind: "end", fence: 1, body: %{"how" => "now"}}], %{}, view)
      {:settle, 1, :refused, :no_session}
  """

  alias CodingAgentFramework.Sessions.{Table, Turn}
  alias CodingAgentFramework.Stream.{Fold, Interrupt}

  @type order :: %{
          :n => pos_integer,
          :kind => String.t(),
          :fence => integer,
          :body => map,
          optional(any) => any
        }
  @type act :: %{
          state: :begun | :handed | :hooked | :settled,
          boot: String.t(),
          deadline: integer | nil
        }
  @type view :: %{
          :row => map | nil,
          :fold => map | nil,
          :ran => boolean,
          :boot => String.t(),
          :now => integer,
          :commit => String.t(),
          :store => String.t(),
          :runs_with => String.t() | nil,
          optional(:unreadable) => boolean,
          optional(:words) => %{pos_integer => :delivered | :back | :unknown}
        }
  @type outcome :: :done | :refused | :unknown
  @type job ::
          {:start, map}
          | {:message, String.t(), String.t()}
          | {:take_back, String.t()}
          | {:unhook, String.t(), :back | :unknown, integer}
          | {:interrupt, String.t(), String.t(), String.t()}
          | {:end, :after_messages | :now | {:own, String.t()}}
  @type step ::
          {:settle, pos_integer, outcome, term}
          | {:act, pos_integer, job}
          | {:word, String.t()}
          | :wait

  # What the instance may set in an agent's environment, each with its shape. No secret and no
  # path fits: a node has its own.
  @variables %{
    "CAF_DB_PREFIX" => ~r/\A[a-z0-9_]{1,63}\z/,
    # No `Artifact` tool, whose text costs about 10,000 tokens a call (F-1067).
    "CLAUDE_CODE_DISABLE_ARTIFACT" => ~r/\A1\z/
  }

  @free Table.free()

  @doc """
  The message of an order whose turn waits for the commands that it leaves (`model/tla/HostChain.tla`, rule 1),
  or nil: a start's first message, and one whose order says `chain`, as an order that carries an end does.

      iex> alias CodingAgentFramework.Sessions.Orders
      iex> Orders.chain(%{kind: "message", body: %{"uuid" => "u1", "text" => "It ended.", "chain" => true}})
      "u1"
      iex> Orders.chain(%{kind: "message", body: %{"uuid" => "u1", "text" => "hi"}})
      nil
  """
  @spec chain(order | map) :: String.t() | nil
  def chain(%{kind: "start"} = order), do: uuid(order)
  def chain(%{body: %{"chain" => true}} = order), do: uuid(order)
  def chain(_order), do: nil

  @doc "The names of the launch variables an order to start may set."
  @spec variables() :: [String.t()]
  def variables, do: Map.keys(@variables)

  @doc """
  An order's body, checked: every field it must have, and none it does not know. So a field that
  a newer instance adds is refused by name, and never passed over.

      iex> CodingAgentFramework.Sessions.Orders.read(%{kind: "message", body: %{"uuid" => "u1"}})
      {:refused, {:bad, "text"}}
      iex> CodingAgentFramework.Sessions.Orders.read(%{kind: "end", body: %{"how" => "now"}})
      {:ok, {:end, :now}}
  """
  @spec read(map) :: {:ok, job} | {:refused, {:bad, String.t()} | {:unknown_kind, String.t()}}
  def read(%{kind: "start", body: body}) do
    with :ok <- fields(body, start_fields()) do
      %{"viewer" => [columns, rows], "first" => first} = body

      {:ok,
       {:start,
        %{
          commit: body["commit"],
          start_id: body["start_id"],
          account: body["account"],
          project: body["project"],
          branch: body["branch"],
          model: body["model"],
          effort: body["effort"],
          parent: body["parent"],
          meta: body["meta"],
          resume: body["resume"],
          permission_mode: body["permission_mode"],
          viewer: {columns, rows},
          variables: body["variables"] || %{},
          first: %{uuid: first["uuid"], text: first["text"]}
        }}}
    end
  end

  def read(%{kind: kind, body: body}) when kind in ["message", "now"] do
    with :ok <- fields(body, Map.put(message_fields(), "chain", &(&1 in [nil, true]))),
         do: {:ok, {:message, body["uuid"], body["text"]}}
  end

  def read(%{kind: "end", body: %{"how" => "own"} = body}) do
    with :ok <- fields(body, %{"how" => &(&1 == "own"), "connection" => &text?/1}),
         do: {:ok, {:end, {:own, body["connection"]}}}
  end

  def read(%{kind: "end", body: body}) do
    with :ok <- fields(body, %{"how" => &(&1 in ["after_messages", "now"])}),
         do: {:ok, {:end, if(body["how"] == "now", do: :now, else: :after_messages)}}
  end

  def read(%{kind: "interrupt", body: body}) do
    with :ok <- fields(body, %{"turn" => &text?/1, "connection" => &text?/1}),
         do: {:ok, {:interrupt, body["turn"], body["connection"]}}
  end

  def read(%{kind: kind}), do: {:refused, {:unknown_kind, kind}}

  defp start_fields do
    text = &text?/1
    maybe = &(&1 == nil or text?(&1))

    %{
      "commit" => text,
      # The start's row in `HostGit.Starts`: its marks on this host carry that number.
      "start_id" => &(is_integer(&1) and &1 > 0),
      "account" => text,
      "project" => text,
      "branch" => text,
      "model" => text,
      "parent" => text,
      "permission_mode" => text,
      "effort" => maybe,
      "resume" => maybe,
      "meta" => &(&1 == nil or is_map(&1)),
      "first" => &(is_map(&1) and fields(&1, message_fields()) == :ok),
      "viewer" => &match?([c, r] when is_integer(c) and is_integer(r) and c > 0 and r > 0, &1),
      "variables" => &(&1 == nil or variables?(&1))
    }
  end

  defp message_fields, do: %{"uuid" => &text?/1, "text" => &is_binary/1}

  defp fields(body, checks) do
    bad = Enum.find(Enum.sort(checks), fn {name, ok?} -> not ok?.(body[name]) end)

    case {bad, Map.keys(body) -- Map.keys(checks)} do
      {nil, []} -> :ok
      {nil, [name | _]} -> {:refused, {:bad, name}}
      {{name, _}, _} -> {:refused, {:bad, name}}
    end
  end

  defp text?(value), do: is_binary(value) and value != ""

  defp variables?(%{} = given) do
    Enum.all?(given, fn {name, value} ->
      is_map_key(@variables, name) and is_binary(value) and value =~ @variables[name]
    end)
  end

  defp variables?(_), do: false

  @doc """
  The key a start carries onto its row: the id of the node's store, the order's number and its
  fence. The numbers begin again with a new store, so the number alone could name two orders.

      iex> CodingAgentFramework.Sessions.Orders.key("5f", %{n: 17, fence: 2})
      "5f:17:2"
  """
  @spec key(String.t(), map) :: String.t()
  def key(store, %{n: n, fence: fence}), do: "#{store}:#{n}:#{fence}"

  @doc """
  The fence of the run that a row holds, from its key: nil for a row that no order made.

      iex> alias CodingAgentFramework.Sessions.Orders
      iex> {Orders.fence(%{start_order: "3:17:2"}), Orders.fence(%{start_order: nil})}
      {2, nil}
  """
  @spec fence(map | nil) :: integer | nil
  def fence(%{start_order: key}) when is_binary(key),
    do: key |> String.split(":") |> List.last() |> String.to_integer()

  def fence(_), do: nil

  @doc """
  The number of the order in a run's key, or nil for a text that is no key.

      iex> alias CodingAgentFramework.Sessions.Orders
      iex> {Orders.number("5f:17:2"), Orders.number("17")}
      {17, nil}
  """
  @spec number(term) :: pos_integer | nil
  def number(key) when is_binary(key) do
    case Regex.run(~r/:(\d+):\d+\z/, key) do
      [_, n] -> String.to_integer(n)
      nil -> nil
    end
  end

  def number(_), do: nil

  @doc """
  Whether the agent's process is over: no process of its row may live, and its log is read to the
  end (`Over`). A row whose process never lived has nothing to read.
  """
  @spec over?(view) :: boolean
  def over?(%{row: nil}), do: true

  def over?(%{row: row, fold: fold}),
    do: row.status in @free and (fold == nil or fold.gone or not fold.live_seen)

  @doc """
  The next step for one agent. `orders` are its orders in the order of their numbers, `acts` what
  the node's store says of each by number. Call it again after each step, with the rows read
  anew, and at each cue; not while an act of the agent runs.
  """
  @spec next([order], %{pos_integer => act}, view) :: step
  def next(orders, acts, view) do
    open = Enum.reject(orders, &(state(acts, &1) == :settled))
    {interrupts, others} = Enum.split_with(open, &(&1.kind == "interrupt"))

    cond do
      step = Enum.find_value(open, &hook_ended(&1, acts[&1.n], view)) -> step
      uuid = owed(open, view.fold) -> {:word, uuid}
      step = interrupt(interrupts, others, acts, view) -> step
      true -> line(others, acts, view)
    end
  end

  # The step of the oldest interrupt, or nil while it waits for its outcome. Only `Stream`'s word or the
  # deadline settles one that was begun and is not in the fold: its call may still be under way.
  defp interrupt([], _others, _acts, _view), do: nil

  defp interrupt([%{n: n} = order | _], others, acts, view) do
    id = "interrupt-" <> key(view.store, order)

    case {read(order), acts[n], Interrupt.outcome(view.fold, id)} do
      {{:refused, reason}, _, _} ->
        {:settle, n, :refused, reason}

      {_, _, :open} ->
        nil

      {_, _, {outcome, reason}} ->
        {:settle, n, outcome, reason}

      {{:ok, {_, turn, name}}, act, nil} ->
        asks(order, {:interrupt, id, turn, name}, act, others, view)
    end
  end

  defp asks(%{n: n} = order, job, act, others, view) do
    cond do
      act != nil and view[:unreadable] == true -> {:settle, n, :unknown, :row_unreadable}
      # Its process ended, and the fold of a later run does not say whether that one read the line.
      act != nil and fence(view.row) != order.fence -> {:settle, n, :unknown, :exited}
      act != nil and late?(act, view) -> {:settle, n, :refused, :late}
      act != nil -> {:act, n, job}
      fence(view.row) != order.fence -> {:settle, n, :refused, :no_process}
      over?(view) or view.fold == nil -> {:settle, n, :refused, :no_process}
      Enum.any?(others, &now?/1) -> {:settle, n, :refused, :ended}
      true -> {:act, n, job}
    end
  end

  # What the end of a hook comes to (`HostNow.tla`, rule 4), or nil. It comes before every other order
  # of the agent. One that did not go in surely is out of the fold before its order changes.
  defp hook_ended(%{n: n} = order, %{state: :hooked, deadline: deadline} = act, view) do
    case Map.get(view, :words, %{})[n] do
      :delivered -> {:settle, n, :done, :tool_call}
      nil -> if late?(act, view), do: {:act, n, {:unhook, uuid(order), :unknown, deadline}}
      word -> {:act, n, {:unhook, uuid(order), word, deadline}}
    end
  end

  defp hook_ended(_order, _act, _view), do: nil

  @doc """
  The `now` orders that a tool call's hook may take for `session` (`HostNow.tla`, rule 2): the oldest
  ones whose texts, with a blank line between two, have at most `room` characters. It passes the
  messages that wait for the turn's end. None goes while a hook has one, while a start or an end
  waits, or to another run than the one it is for.

      iex> alias CodingAgentFramework.Sessions.Orders
      iex> now = &%{n: &1, kind: "now", fence: 1, body: %{"uuid" => &2, "text" => "hi"}}
      iex> row = %{status: "running", session_id: "s1", start_order: "5f:1:1"}
      iex> fold = %{messages: %{}}
      iex> ask = %{session: "s1", room: 6}
      iex> orders = [now.(2, "u2"), now.(3, "u3"), now.(4, "u4")]
      iex> for o <- Orders.hookable(orders, %{}, {row, fold}, ask), do: o.n
      [2, 3]
  """
  @spec hookable([order], %{pos_integer => act}, {map | nil, map | nil}, map) :: [order]
  def hookable(orders, acts, {row, fold}, %{session: session, room: room}) do
    open = Enum.reject(orders, &(state(acts, &1) == :settled))
    here? = match?(%{status: "running", session_id: ^session}, row) and fold != nil
    alone? = Enum.all?(open, &(&1.kind in ["message", "now"] and state(acts, &1) != :hooked))

    if here? and alone? do
      open
      |> Enum.filter(&(&1.kind == "now" and state(acts, &1) != :handed))
      |> Enum.take_while(&(acts[&1.n] == nil and hookable?(&1, row, fold)))
      |> fit(room)
    else
      []
    end
  end

  # One that the fold has is of an earlier order: it goes in again as a line.
  defp hookable?(order, row, fold) do
    match?({:ok, _}, read(order)) and fence(row) == order.fence and
      not is_map_key(fold.messages, uuid(order))
  end

  defp fit(orders, room) do
    {fit, _left} =
      Enum.flat_map_reduce(orders, room + 2, fn order, left ->
        left = left - String.length(order.body["text"]) - 2
        if left >= 0, do: {[order], left}, else: {:halt, left}
      end)

    fit
  end

  # The word that is owed (`Owed`): an undelivered message with no open order has its outcome, since
  # an order goes only once its outcome is stored. So a node that starts again finds it here.
  defp owed(_open, nil), do: nil

  defp owed(open, fold) do
    lost = for {uuid, %{state: :undelivered}} <- fold.messages, do: uuid
    if lost != [], do: Enum.min(lost -- Enum.map(open, &uuid/1), fn -> nil end)
  end

  @doc """
  The uuid of the message that an order carries, a start's first one too: nil for one with none.

      iex> alias CodingAgentFramework.Sessions.Orders
      iex> Orders.uuid(%{kind: "message", body: %{"uuid" => "u1", "text" => "hi"}})
      "u1"
      iex> Orders.uuid(%{kind: "end", body: %{"how" => "now"}})
      nil
  """
  @spec uuid(order | map) :: String.t() | nil
  def uuid(order) do
    case read(order) do
      {:ok, {:start, start}} -> start.first.uuid
      {:ok, {:message, uuid, _}} -> uuid
      _ -> nil
    end
  end

  defp line([], _acts, _view), do: :wait

  defp line([order | rest], acts, view) do
    passed = Enum.any?(rest, &now?/1)
    state = state(acts, order)

    case if(state == :hooked, do: :wait, else: step(order, acts[order.n], passed, view)) do
      # Its line went in, or a hook has it, so the orders behind it go on. An end `after_messages`
      # waits for the outcome of each message before it.
      :wait when state == :hooked or (state == :handed and order.kind in ["message", "now"]) ->
        line(Enum.take_while(rest, &(&1.kind != "end" or now?(&1))), acts, view)

      :wait ->
        :wait

      {:act, job} ->
        {:act, order.n, job}

      {outcome, reason} ->
        {:settle, order.n, outcome, reason}
    end
  end

  @doc """
  What this build carries out that an older one does not know, for the hello of a node (`Link.Node`, `knows:`).
  The instance orders an own end only of a node that says so.

      iex> CodingAgentFramework.Sessions.Orders.knows()
      ["own_end", "interrupt"]
  """
  @spec knows() :: [String.t()]
  def knows, do: ["own_end", "interrupt"]

  @doc """
  Whether an own end still holds (`model/tla/HostIdle.tla`, rule 5): it names the connection that the node has, and
  nothing for the agent to do is stored behind it. `connection` is nil while there is none.

      iex> alias CodingAgentFramework.Sessions.Orders
      iex> Orders.own("c7", "c7", [%{kind: "end"}])
      :ok
      iex> {Orders.own("c7", "c8", []), Orders.own("c7", "c7", [%{kind: "message"}])}
      {{:refused, :stale}, {:refused, :stale}}
  """
  @spec own(String.t(), String.t() | nil, [map]) :: :ok | {:refused, :stale}
  def own(name, connection, behind) do
    if name == connection and Enum.all?(behind, &(&1.kind == "end")),
      do: :ok,
      else: {:refused, :stale}
  end

  @doc """
  Whether an order is an end that waits for no message and no turn.

      iex> alias CodingAgentFramework.Sessions.Orders
      iex> Orders.now?(%{kind: "end", body: %{"how" => "now"}})
      true
      iex> Orders.now?(%{kind: "end", body: %{"how" => "after_messages"}})
      false
  """
  @spec now?(order | map) :: boolean
  def now?(order), do: order.kind == "end" and order.body["how"] == "now"

  defp state(acts, order), do: get_in(acts, [order.n, :state])

  defp step(order, act, passed, view) do
    case read(order) do
      {:ok, {:start, start}} -> start(start, key(view.store, order), act, view)
      {:ok, {:message, uuid, _} = job} -> message(job, uuid, order, act, passed, view)
      {:ok, {:end, _} = job} -> stop(job, view)
      # Nothing of it was begun: the body is read before each mark.
      {:refused, reason} -> {:refused, reason}
    end
  end

  # A start. Only a row that names it says what became of it (`JudgedStart`). While none does, it
  # is called, again after a restart too: `Sessions` refuses a key that its row has.
  defp start(start, key, act, view) do
    first = start.first.uuid

    case view.row do
      %{start_order: ^key} = row ->
        started(row, first, act, view)

      # The refusal stays `commit`, the only one after which an instance of any release lets the start wait again.
      _ when act == nil and start.commit not in [view.commit, view.runs_with] ->
        {:refused, {:commit, view.commit}}

      # The run before it ended, and its log is not read to the end: its last report comes first.
      %{status: status} when act == nil and status in @free ->
        if over?(view), do: {:act, {:start, Map.put(start, :order, key)}}, else: :wait

      # No call of it runs now, but a late one may still write its row.
      _ ->
        if act != nil and late?(act, view),
          do: {:unknown, :deadline},
          else: {:act, {:start, Map.put(start, :order, key)}}
    end
  end

  defp started(%{status: "starting"}, _first, _act, _view), do: :wait

  # It runs. Its first message shares its outcome, so it is done once that was replayed.
  defp started(%{status: status}, first, act, view) when status in ["running", "stopping"] do
    cond do
      delivered?(view, first) -> {:done, nil}
      late?(act, view) -> {:unknown, :no_replay}
      true -> :wait
    end
  end

  defp started(%{status: "refused"} = row, first, act, view) do
    cond do
      not over?(view) -> :wait
      delivered?(view, first) -> {:unknown, row.reason}
      # The record that a process ran may be what the loss of power took.
      dark?(act, view) -> {:unknown, :power_lost}
      act.state == :handed -> {:unknown, row.reason}
      marked?(view, first) -> {:act, {:take_back, first}}
      true -> {:refused, why(view)}
    end
  end

  defp started(%{status: status} = row, first, _act, view) when status in @free do
    cond do
      not over?(view) -> :wait
      delivered?(view, first) -> {:done, nil}
      true -> {:unknown, row.reason}
    end
  end

  defp started(row, _first, _act, _view), do: {:unknown, row.reason}

  # A message (`Judged`). A run of another fence is not the one it is for.
  defp message(job, uuid, order, act, passed, view) do
    cond do
      delivered?(view, uuid) -> {:done, nil}
      act != nil and view[:unreadable] == true -> {:unknown, :row_unreadable}
      act == nil and fence(view.row) != order.fence -> {:refused, :no_process}
      over?(view) -> message_over(uuid, act, view)
      view.fold == nil -> if passed, do: {:refused, :ended}, else: :wait
      true -> message_lives(job, act, passed, view)
    end
  end

  defp message_over(uuid, act, view) do
    cond do
      # Never marked, and a mark is a synced row.
      act == nil or not marked?(view, uuid) -> {:refused, :no_process}
      dark?(act, view) -> {:unknown, :power_lost}
      act.state == :handed -> {:unknown, :no_replay}
      true -> {:act, {:take_back, uuid}}
    end
  end

  # The process lives. An end `now` behind it takes the line back, unless a claim has it. One
  # that reads undelivered is of an earlier process, and goes in again under its own uuid.
  defp message_lives({:message, uuid, _} = job, act, passed, view) do
    writing = Fold.outcome(view.fold, uuid) == :writing

    cond do
      act != nil and act.state == :handed -> :wait
      writing and passed -> {:act, {:take_back, uuid}}
      writing -> :wait
      passed -> {:refused, :ended}
      true -> message_goes(Fold.check(view.fold, job), job)
    end
  end

  defp message_goes(:ok, job), do: {:act, job}
  defp message_goes({:refused, _}, _job), do: :wait

  # An end (`JudgedEnd`). A row that is free has no process and a dead socket.
  defp stop({:end, how} = job, view) do
    case view.row do
      nil ->
        {:refused, :no_session}

      %{status: status} when status in @free ->
        {:done, nil}

      %{status: status} = row when status in ["unknown", "orphan"] ->
        {:unknown, row.reason}

      # Its process is gone, and `Sessions` still ends what is left in its scope (F-1016).
      %{status: "stopping", reason: "left"} ->
        :wait

      # An earlier stop met its deadline with the process alive.
      %{status: "stopping", reason: reason} when reason != nil ->
        {:unknown, reason}

      %{status: "stopping"} ->
        :wait

      _ when how == :now ->
        {:act, job}

      # `HostIdle.tla`, rules 5 and 10, by the rule of a delegate on the instance's own host.
      _ when is_tuple(how) ->
        if Turn.stream(view.fold) == :ended, do: {:act, job}, else: {:refused, stale(view.fold)}

      _ ->
        if idle?(view), do: {:act, job}, else: :wait
    end
  end

  # What lasts is named (`Facts`). A turn that runs is over by itself, and the fold keeps the last result meanwhile.
  defp stale(%{idle: true, gone: false} = fold) do
    cond do
      Turn.stream(fold) == :logged_out ->
        {:stale, :login}

      map_size(fold.tasks) > 0 ->
        {:stale, Map.new(fold.tasks, fn {id, task} -> {id, task[:name]} end)}

      true ->
        :stale
    end
  end

  defp stale(_fold), do: :stale

  defp idle?(%{fold: fold}), do: fold != nil and fold.idle and not fold.gone

  @doc "Whether the session of an agent's `fold`, or nil, took message `uuid`."
  @spec delivered?(%{:fold => map | nil, optional(any) => any}, String.t()) :: boolean
  def delivered?(view, uuid),
    do: marked?(view, uuid) and Fold.outcome(view.fold, uuid) not in [:writing, :undelivered]

  # A mark that was passed over is of an earlier order, and that one has its outcome.
  defp marked?(%{fold: nil}, _uuid), do: false

  defp marked?(%{fold: fold}, uuid),
    do: Fold.outcome(fold, uuid) != :none and not Fold.passed?(fold, uuid)

  defp dark?(act, view), do: act != nil and act.boot != view.boot
  defp late?(act, view), do: view.now >= act.deadline

  @doc """
  What the answer of an act settles, with the rows read after it: an outcome, `:handed` for a
  message whose line a claim took, `:open` for one that a hook had and that may go in anew, `:look`
  when the rows say it now (`next/3`), or `:wait` when only a later cue can: asked again at once, the
  same act would get the same answer.

      iex> alias CodingAgentFramework.Sessions.Orders
      iex> view = %{row: nil, fold: nil, ran: false, boot: "b", now: 0, commit: "c", runs_with: nil, store: "5f"}
      iex> act = %{state: :begun, boot: "b", deadline: nil}
      iex> Orders.answered({:take_back, "u1"}, {:ok, :back}, act, view)
      {:refused, :no_process}
      iex> Orders.answered({:message, "u1", "hi"}, {:ok, %{uuid: "u1"}}, act, view)
      :handed
  """
  @spec answered(job, term, act, view) :: {outcome, term} | :handed | :open | :look | :wait
  # The row of the start says what became of it. A refusal that wrote no row is its own word.
  def answered({:start, _}, {:refused, {:order_made, _}}, _act, _view), do: :look

  def answered({:start, %{order: key}}, {:refused, reason}, _act, view) do
    case view.row do
      %{start_order: ^key} -> :look
      _ -> {:refused, reason}
    end
  end

  def answered({:start, _}, {:ok, _}, _act, _view), do: :look
  # The start is over, and what its setup left is ended apart from it (`Setups`).
  def answered({:start, _}, {:unknown, {:setup_left, _} = why}, _act, _view), do: {:unknown, why}
  def answered({:start, _}, {:unknown, _}, _act, _view), do: :wait

  def answered({:message, _, _}, {:ok, _}, _act, _view), do: :handed

  # Nothing was marked, and a later look may find the turn ended or the process gone.
  def answered({:message, _, _}, {:refused, reason}, _act, _view)
      when reason in [:turn_running, :message_waiting, :not_live, :gone, :ending, :duplicate_uuid],
      do: :wait

  def answered({:message, _, _}, {:refused, reason}, _act, _view), do: {:refused, reason}
  def answered({:message, _, _}, {:unknown, _}, _act, _view), do: :wait

  def answered({:take_back, _}, {:ok, :back}, act, view) do
    cond do
      dark?(act, view) -> {:unknown, :power_lost}
      not over?(view) -> {:refused, :ended}
      match?(%{status: "refused"}, view.row) -> {:refused, why(view)}
      true -> {:refused, :no_process}
    end
  end

  def answered({:take_back, _}, {:refused, :claimed}, _act, _view), do: :handed
  def answered({:take_back, _}, _other, _act, _view), do: :wait

  # The deadline names the mark: a write that ran late must not open what another hook has by then.
  def answered({:unhook, _, why, deadline}, {:ok, :out}, %{deadline: deadline}, _view),
    do: if(why == :back, do: :open, else: {:unknown, :tool_call})

  def answered({:unhook, _, _, _}, {:ok, :out}, _act, _view), do: :look
  def answered({:unhook, _, _, _}, _other, _act, _view), do: :wait

  # Nothing was written. After no answer the next look finds it in the fold, or asks again.
  def answered({:interrupt, _, _, _}, {:refused, reason}, _act, _view), do: {:refused, reason}
  def answered({:interrupt, _, _, _}, {:ok, :asked}, _act, _view), do: :look
  def answered({:interrupt, _, _, _}, _other, _act, _view), do: :wait

  def answered({:end, _}, {:ok, :stopped}, _act, _view), do: {:done, nil}
  # Its first write met a busy store, so it did nothing (`Sessions.stop/3`).
  def answered({:end, _}, {:unknown, :store_busy}, _act, _view), do: :wait
  # The process is gone. The row says when its scope is empty.
  def answered({:end, _}, {:unknown, {:left, _}}, _act, _view), do: :wait
  def answered({:end, _}, {:unknown, reason}, _act, _view), do: {:unknown, reason}

  def answered({:end, _}, {:refused, {:not_delegate, _} = reason}, _act, _view),
    do: {:refused, reason}

  # The agent runs again since, so the run that the end was for is over.
  def answered({:end, _}, {:refused, {:other_run, _}}, _act, _view), do: {:done, nil}
  def answered({:end, _}, {:refused, _}, _act, _view), do: :wait

  # Why a start was refused. One whose process ran must say so: it may have changed the worktree.
  defp why(%{ran: true, row: row}), do: {:ran, row.reason}
  defp why(%{row: row}), do: row.reason
end
