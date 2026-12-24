defmodule CodingAgentFramework.Store.Skip do
  @moduledoc """
  Keeps a part running when the store is busy (F-469): a tick, a cue or a call that meets
  `CodingAgentFramework.Store.Busy` ends as an explicit outcome, never as a crash of the part.

  Every part writes one SQLite file, and another connection may hold its write lock for all of
  `CodingAgentFramework.Store.busy_bound/0` on a loaded host. A part that crashed on that
  restarted every part after it in the tree's `:rest_for_one` order, and the runs in flight with
  them. Only `Store.Busy` is caught here: any other error still crashes the part.

    * `tick/3` runs a tick's work. When it meets a busy store, the tick is skipped: the part keeps
      the state it had before the tick, counts the skip in its state's `:busy` map, and logs one
      warning per streak of skipped ticks. The part arms its next tick as it always does, so the
      work runs again at its next normal tick, with no retry of its own.
    * `call/2` runs a `handle_call`. When it meets a busy store, the caller gets
      `{:unknown, :store_busy}` and the part keeps the state it had before the call.
    * `steps/4` and `write/3` stop a loop of several writes at the first busy one, and keep the
      state up to the last step that committed.
    * `owe/4` runs a message's callback (F-790). When it meets a busy store, the message is
      kept in the state's `:owed`, and `repay/1` sends it to the part again later, one at a
      time, so an answer that comes only once is never lost.

  Going back to the state from before the work is right only for work that makes one write and
  does nothing outside the process before it: the write that `Store.transaction/2` began is
  rolled back, and nothing else happened. Work that makes several writes, and sends, monitors,
  starts tasks or arms timers between them, runs each write in `steps/4` or `write/3` instead,
  so a step that committed and was told keeps its own state changes.

  A part's open of its file is not guarded here. An up-to-date file's open takes no write lock,
  so a busy store fails no start (F-810). The exception is a file's first open after an update
  that adds a column or an index: it writes the change, so a store that stays busy for the whole
  bound refuses that open (`{:refused, {:sqlite, :busy}}`), and the part does not start.

      iex> alias CodingAgentFramework.Store
      iex> busy = fn _state -> raise Store.Busy, waited: 2001 end
      iex> state = Store.Skip.tick(Example, %{n: 1}, busy)
      iex> state.busy
      %{skipped: 1, streak: 1}
      iex> state = Store.Skip.tick(Example, state, &%{&1 | n: 2})
      iex> {state.n, state.busy}
      {2, %{skipped: 1, streak: 0}}
      iex> Store.Skip.call(%{n: 2}, fn -> raise Store.Busy, waited: 2001 end)
      {:reply, {:unknown, :store_busy}, %{n: 2}}
      iex> step = fn n, s -> if n == 3, do: raise(Store.Busy, waited: 2001), else: %{s | n: n} end
      iex> {:busy, state} = Store.Skip.steps(Example, %{n: 0}, [1, 2, 3, 4], step)
      iex> {state.n, state.busy}
      {2, %{skipped: 1, streak: 1}}
  """

  require Logger

  alias CodingAgentFramework.Store.Busy

  @typedoc "Skipped ticks: all of them, and those since the last tick that ran."
  @type count :: %{skipped: non_neg_integer, streak: non_neg_integer}

  @doc """
  Runs `work.(state)` and answers the state it answers, with the streak of skipped ticks ended.
  When `work` meets a busy store, answers `state` with the skip counted, and `part` names the
  part in the log line (see the module doc). A skip that `work` counted itself, in `steps/4` or
  `write/3`, keeps the streak going.
  """
  @spec tick(module, state, (state -> state)) :: state when state: map
  def tick(part, state, work) do
    ended(state, work.(state))
  rescue
    busy in Busy -> skipped(part, state, busy)
  end

  # The streak ends with work that ran, unless the work counted a skip of its own.
  defp ended(state, ran) do
    %{skipped: before} = count(state)

    case ran do
      %{busy: %{streak: 0}} -> ran
      %{busy: %{skipped: skipped}} when skipped > before -> ran
      ran -> Map.put(ran, :busy, %{count(ran) | streak: 0})
    end
  end

  @doc """
  Runs `handle.()`, a `handle_call`'s body, and answers what it answers. When it meets a busy
  store, answers `{:reply, {:unknown, :store_busy}, state}`. Use it only for a call whose
  writes are one, with nothing done outside the process before it.
  """
  @spec call(state, (-> tuple)) :: tuple when state: map
  def call(state, handle) do
    handle.()
  rescue
    Busy -> {:reply, {:unknown, :store_busy}, state}
  end

  @doc """
  Runs `step.(item, state)` for each item in turn, and answers `{:ok, state}` after the last.
  When a step meets a busy store, answers `{:busy, state}` at once: the state after the last
  step that ran, with the skip counted. Each step makes its write before it acts outside the
  process, so a step that met the busy store did nothing.
  """
  @spec steps(module, state, Enumerable.t(), (term, state -> state)) ::
          {:ok, state} | {:busy, state}
        when state: map
  def steps(part, state, items, step) do
    Enum.reduce_while(items, {:ok, state}, fn item, {:ok, state} ->
      case write(part, state, fn -> step.(item, state) end) do
        {:ok, state} -> {:cont, {:ok, state}}
        busy -> {:halt, busy}
      end
    end)
  end

  @doc """
  Runs `write.()`, one write, and answers `{:ok, result}`. When it meets a busy store, answers
  `{:busy, state}` with the skip counted, so the caller stops its loop there.
  """
  @spec write(module, state, (-> result)) :: {:ok, result} | {:busy, state}
        when state: map, result: term
  def write(part, state, write) do
    {:ok, write.()}
  rescue
    busy in Busy -> {:busy, skipped(part, state, busy)}
  end

  @doc """
  Runs `work.(state)`, the callback of `message`, and answers the state it answers. When it
  meets a busy store, answers `state`, the state from before the message, with the skip counted
  and `message` kept at the end of `state.owed`, once. `repay/1` sends it again later.

  A kept message runs whole again. So in one callback, no store call that a busy store can stop
  comes after an act outside the process: a reply, a claim or an answer in another part, a
  signal, a task started, a message sent, a timer armed, a file or a process made. A store
  call may follow an act only when it is guarded (a busy store skips it with nothing lost, as
  in `write/3`), or when the act is behind a mark written before it, which a second run reads
  and does not act again. Otherwise split the callback at the act: send the rest as its own
  message, with what it needs kept in the state.

  A message that ran is no longer owed. When it is the one `repay/1` sent, the next owed one is
  sent; when that one meets the busy store again, it stays first, and the round ends.

      iex> alias CodingAgentFramework.Store
      iex> busy = fn _state -> raise Store.Busy, waited: 2001 end
      iex> state = Store.Skip.owe(Example, %{n: 1}, {:answer, 1}, busy)
      iex> {state.n, state.owed, state.busy}
      {1, [{:answer, 1}], %{skipped: 1, streak: 1}}
      iex> state = Store.Skip.owe(Example, state, {:answer, 1}, busy)
      iex> state.owed
      [{:answer, 1}]
      iex> state = Store.Skip.owe(Example, state, {:answer, 1}, &%{&1 | n: 2})
      iex> {state.n, state.owed, state.busy}
      {2, [], %{skipped: 2, streak: 0}}
  """
  @spec owe(module, state, term, (state -> state)) :: state when state: map
  def owe(part, state, message, work) do
    repaid = Map.get(state, :repaying) == message
    # The work may owe more itself, as an answer another part could not take.
    ran = ended(state, work.(state))
    ran = Map.put(ran, :owed, List.delete(owed(ran), message))
    if repaid, do: next(Map.put(ran, :repaying, nil)), else: ran
  rescue
    busy in Busy ->
      owed = owed(state)
      owed = if message in owed, do: owed, else: owed ++ [message]
      repaying = if Map.get(state, :repaying) == message, do: nil, else: Map.get(state, :repaying)

      skipped(part, state, busy) |> Map.put(:owed, owed) |> Map.put(:repaying, repaying)
  end

  @doc """
  Sends the oldest owed message to this process, unless one sent before has not run yet.
  Call it at a part's look or cue. The message runs in its own callback, through `owe/4`.

      iex> state = CodingAgentFramework.Store.Skip.repay(%{owed: [:a, :b]})
      iex> {state.repaying, receive(do: (m -> m))}
      {:a, :a}
  """
  @spec repay(state) :: state when state: map
  def repay(state) do
    if Map.get(state, :repaying) == nil, do: next(state), else: state
  end

  @doc """
  Drops the owed messages `drop?` answers true for: the part answered what they were for
  another way, as a call at its deadline. One already sent still runs, as any message does.

      iex> state = CodingAgentFramework.Store.Skip.forget(%{owed: [{:a, 1}, {:b, 2}]}, &match?({:a, _}, &1))
      iex> state.owed
      [{:b, 2}]
  """
  @spec forget(state, (term -> boolean)) :: state when state: map
  def forget(state, drop?), do: Map.put(state, :owed, Enum.reject(owed(state), drop?))

  @doc "A part's owed messages, oldest first."
  @spec owed(map) :: [term]
  def owed(state), do: Map.get(state, :owed, [])

  defp next(state) do
    case owed(state) do
      [] ->
        Map.put(state, :repaying, nil)

      [message | _] ->
        send(self(), message)
        Map.put(state, :repaying, message)
    end
  end

  @doc "A part's skipped ticks, from its state."
  @spec count(map) :: count
  def count(state), do: Map.get(state, :busy, %{skipped: 0, streak: 0})

  defp skipped(part, state, busy) do
    %{skipped: skipped, streak: streak} = count(state)

    # One line when a streak begins, not one per tick: a long hold would fill the log.
    if streak == 0,
      do: Logger.warning("#{inspect(part)} skipped a tick: #{Exception.message(busy)}")

    Map.put(state, :busy, %{skipped: skipped + 1, streak: streak + 1})
  end
end
