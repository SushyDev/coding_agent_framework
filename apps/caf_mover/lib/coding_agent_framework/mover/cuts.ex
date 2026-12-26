defmodule CodingAgentFramework.Mover.Cuts do
  @moduledoc """
  The background commands of a session that only wait, ended for its move (F-888,
  `model/tla/ScriptCut.tla`, `HeldWait.tla`). It runs in the process of the move's step.

  All of them or none, since one that works holds the move anyway:

  1. **Ask** which of them only wait, and for what, with one bound for all.
  2. **Hold** a wait for each thing they wait for, in the agent's name.
  3. **Tell** the agent that a move may end them, and that it must start none of them again.
  4. **Cut** them, side by side. Each cut asks once more while the command stands still: it must
     wait for the same thing, and the held wait must be open.

  When 1 to 3 fail for one command, nothing is ended, the waits held here are canceled, and the next
  step may try again. A cut that is refused lets its command go on, and cancels its wait unless a
  command that ended needs it. After a cut with no known end the wait stays: a second word on the
  run's end is better than none. A wait the agent asked for itself is never canceled.

  `parts` is a map of functions, so this app uses no other:

  | Key | A function of | Answers as |
  |---|---|---|
  | `:waiting` | the agent, its tasks and ms | `Backgrounds.waiting/4` |
  | `:hold` | the agent and an ask (`on:`, `timeout:`, `note:`, `holder:`) | `Waits.ask/4` |
  | `:open` | the agent | `Waits.list/3` |
  | `:drop` | a wait's id and its holder | `Waits.cancel/4` |
  | `:cut` | the agent, a task, who asks, and a look | `Backgrounds.cut/6` |
  """

  require Logger

  @holder "mover"
  # The longest a held wait may last (`Waits`).
  @hold 24 * 60 * 60_000
  @ask 10_000
  # Inside a cut's look, which has 5 s for this and the read of the open waits.
  @look 3_000
  # `Backgrounds.cut/6` answers within 60 s.
  @cut 65_000

  @type said :: {:ok, map} | {:works | :refused | :unknown, term}

  @doc """
  Ends the background commands `tasks` of `agent`, asked by `by`, if each only waits. `tell` stores
  the text it is given for the agent, and answers as `Mailbox.notify/4`. Answers:

    * `{:cut, %{task => answer}}`: each was tried, and `answer` is `Backgrounds.cut/6`'s;
    * `{:none, %{task => why}}`: nothing was ended. `why` is `{:waits, on}` for one that did not
      hold it up, `{:works, why}` or `{:unknown, why}`.

  `word/1` makes one word of either.

      iex> parts = %{waiting: fn "app-main", ["b1"], _ms -> {:ok, %{"b1" => {:works, :declared}}} end}
      iex> CodingAgentFramework.Mover.Cuts.run(parts, "app-main", ["b1"], "mover:laptop", fn _ -> :ok end)
      {:none, %{"b1" => {:works, :declared}}}
  """
  @spec run(map, String.t(), [String.t()], String.t(), (String.t() -> term)) ::
          {:cut | :none, %{String.t() => said}}
  def run(parts, agent, tasks, by, tell) do
    says = ask(parts, agent, tasks)

    with true <- Enum.all?(says, &match?({_, {:waits, _}}, &1)),
         ons = Map.new(says, fn {task, {:waits, on}} -> {task, on} end),
         {:held, ids} <- hold(parts, agent, ons),
         :ok <- told(parts, tell, ons, ids) do
      answers = cut(parts, agent, ons, ids, by)

      drop(
        parts,
        for({task, answer} <- answers, over?(answer), do: ids[task]),
        kept(answers, ids)
      )

      {:cut, answers}
    else
      false -> {:none, says}
      {:not_held, task, why} -> {:none, Map.put(says, task, {:unknown, {:hold, why}})}
      {:not_told, why} -> {:none, Map.new(tasks, &{&1, {:unknown, {:tell, why}}})}
    end
  end

  defp ask(parts, agent, tasks) do
    case parts.waiting.(agent, tasks, @ask) do
      {:ok, says} -> Map.new(tasks, &{&1, Map.get(says, &1, {:unknown, :not_answered})})
      {_, why} -> Map.new(tasks, &{&1, {:unknown, why}})
    end
  end

  # Two commands may wait for one thing, which is one wait.
  defp hold(parts, agent, ons) do
    Enum.reduce_while(ons, {:held, %{}}, fn {task, on}, {:held, ids} ->
      note = "Background command #{task} waits for this too. A move may end #{task} before it."

      case parts.hold.(agent, %{on: on, timeout: @hold, note: note, holder: @holder}) do
        {:ok, {:held, %{id: id}}} ->
          {:cont, {:held, Map.put(ids, task, id)}}

        other ->
          drop(parts, Map.values(ids), [])
          {:halt, {:not_held, task, other}}
      end
    end)
  end

  # Spec: no command is ended before the word that says so is stored.
  defp told(parts, tell, ons, ids) do
    case tell.(text(ons)) do
      {:ok, _} ->
        :ok

      other ->
        drop(parts, Map.values(ids), [])
        {:not_told, other}
    end
  end

  @doc """
  What the agent is told before its commands are ended.

      iex> CodingAgentFramework.Mover.Cuts.text(%{"b1" => %{"run" => "run-7"}}) =~ "b1 (waits for run run-7)"
      true
  """
  @spec text(%{String.t() => map}) :: String.t()
  def text(ons) do
    named =
      Enum.map_join(ons, "; ", fn {task, on} ->
        "#{task} (waits for #{Enum.map_join(on, ", ", fn {k, v} -> "#{k} #{value(v)}" end)})"
      end)

    "This session is moving to another Claude account. These background commands only wait, so " <>
      "the framework may end them now: #{named}. A command that it ends may be reported as " <>
      "\"failed 137\". Do not start it again. What it waits for goes on, and the framework holds " <>
      "that wait for you (tool `waits`): you are woken at its end. A command that is not ended " <>
      "goes on as before, and reports its own end."
  end

  defp value(v) when is_binary(v) or is_number(v), do: to_string(v)
  defp value(v), do: inspect(v)

  defp cut(parts, agent, ons, ids, by) do
    tasks = Map.keys(ons)

    one = fn task ->
      parts.cut.(agent, task, by, fn _seen -> look(parts, agent, task, ons[task], ids[task]) end)
    end

    tasks
    |> Task.async_stream(one,
      max_concurrency: length(tasks),
      timeout: @cut,
      on_timeout: :kill_task
    )
    |> Enum.zip_with(tasks, fn
      {:ok, answer}, task -> {task, answer}
      {:exit, why}, task -> {task, {:unknown, why}}
    end)
    |> Map.new(fn {task, answer} = one ->
      Logger.info("mover: the cut of #{task} of #{agent} answered #{inspect(answer)}")
      one
    end)
  end

  # Spec action Look. What the command waited for a moment ago may have ended, or be another now.
  defp look(parts, agent, task, on, id) do
    with {:ok, %{^task => {:waits, now}}} <- parts.waiting.(agent, [task], @look),
         {true, _} <- {now == on, :other},
         {:ok, open} <- parts.open.(agent),
         {true, _} <- {Enum.any?(open, &(&1.id == id)), :wait_ended} do
      :waits
    else
      {:ok, %{^task => says}} -> says
      {false, why} -> {:works, why}
      {_, why} -> {:unknown, why}
    end
  end

  # The command runs on and tells its own end. While a stop or a cut of it is on its row, or its
  # end is not known, it may still be ended.
  defp over?({:refused, {:stop, _}}), do: false
  defp over?({:refused, _}), do: true
  defp over?(_answer), do: false

  defp kept(answers, ids), do: for({task, answer} <- answers, not over?(answer), do: ids[task])

  defp drop(parts, ids, kept) do
    for id <- Enum.uniq(ids) -- kept do
      case parts.drop.(id, @holder) do
        {:ok, _} -> :ok
        # The agent asked for it too, or it ended meanwhile, which woke the agent.
        {:refused, why} when why in [:not_yours, :ended, :no_wait] -> :ok
        other -> Logger.warning("mover: wait #{id} stays held: #{inspect(other)}")
      end
    end

    :ok
  end

  @doc """
  Whether a command with the answers `words` of its cuts, in order, is not cut again in this move.
  A look with no answer, as on a busy host, says nothing of the command, so it gets a second try.

      iex> alias CodingAgentFramework.Mover.Cuts
      iex> unsure = Cuts.word({:refused, {:works, {:look, {:unknown, :timeout}}}})
      "unknown: look timeout"
      iex> Enum.map([[], [unsure], [unsure, unsure], ["works: run"]], &Cuts.tried?/1)
      [false, false, true, true]
  """
  @spec tried?([String.t()]) :: boolean
  def tried?([]), do: false
  def tried?(["unknown: look" <> _]), do: false
  def tried?(_words), do: true

  @doc """
  An answer of `run/5` in a word or two, for the move's row and its reader.

      iex> alias CodingAgentFramework.Mover.Cuts
      iex> Enum.map([{:ok, %{stopped: true}}, {:waits, %{"run" => "run-7"}}], &Cuts.word/1)
      ["ended", "waits"]
      iex> Enum.map([{:works, :declared}, {:refused, {:works, {:run, "ended"}}}], &Cuts.word/1)
      ["works: declared", "works: run"]
      iex> Enum.map([{:refused, {:stop, "cut"}}, {:unknown, {:timeout, 60_000}}], &Cuts.word/1)
      ["stopping: cut", "unknown: timeout"]
  """
  @spec word(said | {:waits, map}) :: String.t()
  def word({:ok, _}), do: "ended"
  def word({:waits, _on}), do: "waits"
  def word({:refused, {:works, {:look, _} = why}}), do: "unknown: " <> code(why)
  def word({:refused, {:works, why}}), do: "works: " <> code(why)
  def word({:refused, {:stop, state}}), do: "stopping: " <> code(state)
  def word({says, why}), do: "#{says}: " <> code(why)

  # The reason's own name, without what it carries. `{:hold, {:refused, why}}` says both.
  defp code({outcome, why}) when outcome in [:refused, :unknown], do: code(why)
  defp code({step, why}) when step in [:hold, :tell, :look, :cut], do: "#{step} " <> code(why)
  defp code(why) when is_tuple(why) and tuple_size(why) > 0, do: code(elem(why, 0))
  defp code(why) when is_atom(why), do: Atom.to_string(why)
  defp code(why) when is_binary(why), do: String.slice(why, 0, 60)
  defp code(_why), do: "unknown"
end
