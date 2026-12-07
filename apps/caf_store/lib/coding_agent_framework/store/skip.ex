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

  Going back to the state from before the work is right only for work that makes one write and
  does nothing outside the process before it: the write that `Store.transaction/2` began is
  rolled back, and nothing else happened. Work that makes several writes, and sends, monitors,
  starts tasks or arms timers between them, runs each write in `steps/4` or `write/3` instead,
  so a step that committed and was told keeps its own state changes.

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
    %{skipped: before} = count(state)

    case work.(state) do
      %{busy: %{streak: 0}} = ran -> ran
      %{busy: %{skipped: skipped}} = ran when skipped > before -> ran
      ran -> Map.put(ran, :busy, %{count(ran) | streak: 0})
    end
  rescue
    busy in Busy -> skipped(part, state, busy)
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
