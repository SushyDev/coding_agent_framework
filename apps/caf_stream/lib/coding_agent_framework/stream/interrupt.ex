defmodule CodingAgentFramework.Stream.Interrupt do
  @moduledoc """
  An interrupt that names the turn it is for, in the fold of a session (`model/tla/HostInterrupt.tla`).
  Pure: `Stream.interrupt_turn/5` reads the log to its end and writes the line, and `Fold` hands on the
  events that say what the line stopped.

  Claude Code's line names no turn, so `ask/3` looks first. The turn is named by the message that began
  it. A turn that the agent begins by itself while that message's chain is open is the same turn.

  Claude Code answers every interrupt, also one that finds no turn. So the answer is no outcome:

  - the turn that is open at the answer was stopped if a user line that begins with
    `[Request interrupted by user` comes before its result;
  - each background subagent that `task_notification` calls `stopped` between the line and its answer was
    ended by it.

  The fold keeps the last interrupt, so a `Stream` that starts again still has its outcome.
  """

  @line "[Request interrupted by user"
  # The most names that are kept. The count has them all.
  @names 20

  @type t :: %{
          id: String.t(),
          turn: String.t(),
          state: :asked | :answered | :turn | :own_turn | :none | :back | :exited,
          hit: :turn | :own_turn | nil,
          line: boolean,
          names: [String.t()],
          count: non_neg_integer
        }
  @type named :: %{names: [String.t()], count: non_neg_integer}
  @type refusal ::
          :gone
          | :no_message
          | :message_waiting
          | :turn_ended
          | :other_turn
          | :interrupt_open
          | {:commands_open, named}

  @doc """
  Marks interrupt `id` for the turn of message `uuid`, or says why its line must not be written. `fold` was
  read to the log's end.

      iex> alias CodingAgentFramework.Stream.{Fold, Interrupt}
      iex> fold = Fold.mark(Fold.new(), {:message, "u1", "hi"}, "", 0)
      iex> Interrupt.ask(fold, "i1", "u1")
      {:refused, :message_waiting}
      iex> fold = Fold.event(fold, %{"type" => "system", "subtype" => "init", "session_id" => "s"})
      iex> fold = Fold.event(fold, %{"type" => "user", "isReplay" => true, "uuid" => "u1"})
      iex> {:ok, fold} = Interrupt.ask(fold, "i1", "u1")
      iex> {Interrupt.outcome(fold, "i1"), Interrupt.outcome(fold, "i2")}
      {:open, nil}
  """
  @spec ask(map, String.t(), String.t()) :: {:ok, map} | {:refused, refusal}
  def ask(%{gone: true}, _id, _uuid), do: {:refused, :gone}

  def ask(fold, id, uuid) do
    message = fold.messages[uuid]
    runs? = not fold.idle and fold[:began] != nil

    cond do
      match?(%{state: state} when state in [:asked, :answered], fold[:interrupt]) ->
        {:refused, :interrupt_open}

      message == nil ->
        {:refused, :no_message}

      message.state == :writing ->
        {:refused, :message_waiting}

      not (runs? and its_turn?(message)) ->
        {:refused, if(runs?, do: :other_turn, else: :turn_ended)}

      Enum.any?(fold.messages, fn {_, m} -> m.state not in [:delivered, :passed] end) ->
        {:refused, :message_waiting}

      open = others(fold, uuid, message) ->
        {:refused, {:commands_open, open}}

      true ->
        asked = %{id: id, turn: uuid, state: :asked, hit: nil, line: false, names: [], count: 0}
        {:ok, Map.put(fold, :interrupt, asked)}
    end
  end

  # Whether the turn that runs is the message's: its own, or one while its chain is open.
  defp its_turn?(%{state: :delivered, result: nil, exited: exited}), do: not exited
  defp its_turn?(message), do: match?(%{chain: %{closed: false}}, message)

  # What is open that is not the message's. The end of such a command begins a turn, and the line would
  # end such a subagent. A chain with no work left still waits for the turn that its command's end begins.
  defp others(fold, uuid, message) do
    its = Map.keys(get_in(message, [:chain, :work]) || %{}) ++ (fold[:started] || [])
    names = for {id, task} <- Map.drop(fold.tasks, its), do: task[:name] || id

    wakes? =
      Enum.any?(fold.messages, fn {u, m} ->
        u != uuid and match?(%{chain: %{closed: false, work: work}} when work == %{}, m)
      end)

    if names != [] or wakes?,
      do: %{names: names |> Enum.sort() |> Enum.take(@names), count: length(names)}
  end

  @doc "Whether interrupt `id` is the fold's last one."
  @spec asked?(map, String.t()) :: boolean
  def asked?(fold, id), do: match?(%{id: ^id}, fold[:interrupt])

  @doc "The line of `id` was taken back before any claim: it stopped nothing and never will."
  @spec back(map, String.t()) :: map
  def back(fold, id),
    do: change(fold, :asked, &if(&1.id == id, do: %{&1 | state: :back}, else: &1))

  @doc "A background task ended as `stopped`. Between the line and its answer, the line ended it."
  @spec stopped(map, String.t()) :: map
  def stopped(fold, task) do
    name = get_in(fold, [:tasks, task, :name]) || task

    change(fold, :asked, fn i ->
      %{i | names: Enum.take(i.names ++ [name], @names), count: i.count + 1}
    end)
  end

  @doc "Claude Code answered request `id`. With no turn open, the outcome is known."
  @spec answered(map, String.t()) :: map
  def answered(fold, id) do
    change(fold, :asked, fn
      %{id: ^id} = i when fold.began == nil ->
        %{i | state: :none}

      %{id: ^id} = i ->
        its? = its_turn?(fold.messages[i.turn])
        %{i | state: :answered, hit: if(its?, do: :turn, else: :own_turn)}

      other ->
        other
    end)
  end

  @doc "A user line of the turn's own: it may be the one that says that the turn was interrupted."
  @spec line(map, map) :: map
  def line(fold, event),
    do: change(fold, :answered, &if(interrupted?(event), do: %{&1 | line: true}, else: &1))

  # Every user line of a session comes here, so one of another shape is no such line and never raises.
  defp interrupted?(%{"message" => %{"content" => @line <> _}}), do: true

  defp interrupted?(%{"message" => %{"content" => blocks}}) when is_list(blocks),
    do: Enum.any?(blocks, &match?(%{"text" => @line <> _}, &1))

  defp interrupted?(_), do: false

  @doc "The turn's result: the turn was stopped, or it ended by itself."
  @spec ended(map) :: map
  def ended(fold),
    do: change(fold, :answered, &%{&1 | state: if(&1.line, do: &1.hit, else: :none)})

  @doc "The process ended before the outcome was known."
  @spec exited(map) :: map
  def exited(fold) do
    gone = &%{&1 | state: :exited}
    fold |> change(:asked, gone) |> change(:answered, gone)
  end

  defp change(fold, state, change) do
    case fold[:interrupt] do
      %{state: ^state} = i -> Map.put(fold, :interrupt, change.(i))
      _ -> fold
    end
  end

  @doc """
  What came of interrupt `id`: `:open` while nobody can say, and nil when the fold has no such one.

  - `{:done, %{interrupted: what, names: names, count: count}}`: it stopped the named turn (`:turn`), one
    that the agent began by itself after it (`:own_turn`), or no turn and only background subagents
    (`:subagents`). `names` has at most 20 of the subagents that it ended, and `count` counts them all;
  - `{:refused, :turn_ended}`: the turn ended by itself first, and nothing was stopped;
  - `{:refused, :not_written}`: the line was taken back;
  - `{:unknown, :exited}`: the process ended first.
  """
  @spec outcome(map | nil, String.t()) ::
          nil | :open | {:done, map} | {:refused, atom} | {:unknown, atom}
  def outcome(fold, id) do
    case fold && fold[:interrupt] do
      %{id: ^id, state: state} when state in [:asked, :answered] -> :open
      %{id: ^id, state: :none, count: 0} -> {:refused, :turn_ended}
      %{id: ^id, state: :none} = i -> {:done, done(i, :subagents)}
      %{id: ^id, state: :back} -> {:refused, :not_written}
      %{id: ^id, state: :exited} -> {:unknown, :exited}
      %{id: ^id, state: state} = i -> {:done, done(i, state)}
      _ -> nil
    end
  end

  defp done(i, what), do: i |> Map.take([:names, :count]) |> Map.put(:interrupted, what)
end
