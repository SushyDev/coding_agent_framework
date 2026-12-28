defmodule CodingAgentFramework.HostSeats.Acts do
  @moduledoc """
  What a person does about a start on another host that `HostSeats.Symptoms` shows (F-891, unit 7h;
  `model/tla/HostGit.tla`, rules 6 and 8). No process: each runs in the caller's, on the caller's `db`.

  - `ask_again/3`: the host is asked once more about a `host_work`;
  - `choose/5`: which commit is the end, where the branch moved after its end was told;
  - `seen/3`: a `host_tree_gone` was read;
  - `give_up/4`: `HostSeats.give_up/2` on the host's link, or `HostSeats.Removals.give_up/2`;
  - `stop/4`: the agent is not wanted any more, for its parent too.

  The first two are refused `{:removed, host}` for a host that a person removed: nothing asks it any more.

  The word on a `host_unsure` or `host_no_head` is `HostSeats.word/2`.

  `notify` is a function that takes the cue `host_agents:<host>`, as that of `HostSeats.Moves` does. Its
  subscriber calls `Moves.look/2`, so the step that is due now begins at once. Without that it begins at the
  next pass.
  """

  alias CodingAgentFramework.{HostGit, HostSeats, Link, Store}
  alias CodingAgentFramework.HostGit.Starts
  alias CodingAgentFramework.HostSeats.Removals

  @type notify :: (map -> term)
  @typedoc "The commits that a person was shown, and the one of them that they take."
  @type choice :: %{told: String.t(), fetched: String.t(), take: String.t()}

  @doc """
  The host is asked again: its branch is fetched once more, and then the worktree is removed, if the end is
  here. For a start that is over with an end, and whose `stuck` is `lost`, `moved` or `kept`. Another is refused
  `:not_stuck`; one with no end needs `HostSeats.word/2`.
  """
  @spec ask_again(Store.db(), pos_integer, notify) :: {:ok, HostSeats.row()} | {:refused, term}
  def ask_again(db, id, notify) do
    act(db, id, notify, fn row ->
      cond do
        Removals.at(db, row.host) != nil ->
          {:refused, {:removed, row.host}}

        waits?(db, row, ~w(lost moved kept)) ->
          {:ok, _} = Starts.ask_again(db, id)
          {:ok, asked: HostSeats.asked_again(), stuck: nil, stuck_since: nil}

        true ->
          {:refused, :not_stuck}
      end
    end)
  end

  @doc """
  A person says which commit is the end of a start whose `stuck` is `moved`: `take` is `told` or `fetched`, by
  its name. There is no default. Both get a ref here first (`HostGit.keep/3`), so the other one is never lost.

  `at` is the place of the start's project on its host, as `HostGit` takes it, and `opts` are those of
  `HostGit.fetch/3`: a told commit that is not here yet is brought from the host. The answer has the `end`, the
  `other` commit, and `without`, how many commits the other one has and the end does not.

  Refused:

    * `{:not_offered, take}`: it is neither of the two;
    * `:not_stuck`: the start does not wait for a choice;
    * `:changed`: the start's commits are not those that the person was shown;
    * `:again`: the start is ordered to go on, so its end is not known;
    * `{:not_here, told}`: the host has the told commit no more.
  """
  @spec choose(Store.db(), HostGit.at(), pos_integer, choice, keyword) ::
          {:ok, %{end: String.t(), other: String.t(), without: non_neg_integer}}
          | {:refused, term}
          | {:unknown, term}
  def choose(db, at, id, %{told: told, fetched: fetched, take: take}, opts) do
    {notify, opts} = Keyword.pop!(opts, :notify)

    with {:ok, other} <- other(take, told, fetched),
         {:ok, start} <- shown(db, id, told, fetched),
         {:ok, only} <- HostGit.keep(at, start, opts),
         {:ok, _} <- act(db, id, notify, &chosen(db, &1, told, fetched, take)) do
      without = if take == told, do: only.fetched, else: only.told
      {:ok, %{end: take, other: other, without: without}}
    end
  end

  defp other(told, told, fetched), do: {:ok, fetched}
  defp other(fetched, told, fetched), do: {:ok, told}
  defp other(take, _told, _fetched), do: {:refused, {:not_offered, take}}

  # Before any git, so that a page that is old writes no ref.
  defp shown(db, id, told, fetched) do
    row = HostSeats.get(db, id)

    cond do
      row == nil -> {:refused, {:no_start, id}}
      # `HostGit.keep/3` may have to bring a commit from there.
      Removals.at(db, row.host) != nil -> {:refused, {:removed, row.host}}
      not waits?(db, row, ["moved"]) -> {:refused, :not_stuck}
      true -> with(%{ended: ^told, got: ^fetched} = start <- Starts.get(db, id), do: {:ok, start})
    end
    |> case do
      %{} -> {:refused, :changed}
      answer -> answer
    end
  end

  # The same is asked again here, since the start may have changed while git ran.
  defp chosen(db, row, told, fetched, take) do
    if waits?(db, row, ["moved"]) do
      with {:ok, _} <- Starts.choose(db, row.id, %{told: told, fetched: fetched, take: take}),
           do: {:ok, stuck: nil, stuck_since: nil}
    else
      {:refused, :not_stuck}
    end
  end

  @doc "A person read that the worktree of a start was gone. Refused `:not_shown` when that is no symptom."
  @spec seen(Store.db(), pos_integer, notify) :: {:ok, HostSeats.row()} | {:refused, term}
  def seen(db, id, notify) do
    act(db, id, notify, fn _row ->
      if Enum.any?(HostSeats.trees_gone(db), &(&1.id == id)),
        do: {:ok, seen: 1},
        else: {:refused, :not_shown}
    end)
  end

  @doc """
  `HostSeats.give_up/2` on `link`, that of the start's host, and the cue. After `:unknown` the start may be given
  up, so the cue goes out too, if there is such a start.

  The link of a removed host takes nothing, so there it is `HostSeats.Removals.give_up/2`, whose answer names the
  commits.
  """
  @spec give_up(Store.db(), GenServer.server(), pos_integer, notify) ::
          {:ok, [pos_integer] | %{told: String.t() | nil, fetched: String.t() | nil}}
          | {:refused, term}
          | {:unknown, term}
  def give_up(db, link, id, notify) do
    row = HostSeats.get(db, id)
    removed? = row != nil and Removals.at(db, row.host) != nil

    answer =
      if removed?,
        do: Removals.give_up(db, id),
        else: Link.write(link, &HostSeats.give_up(&1, id))

    row = if elem(answer, 0) != :refused, do: row
    if row, do: cue(notify, row)
    answer
  end

  @typedoc """
  What a stop did: `:ordered`, an end goes out; `:on_its_way`, an earlier one does and this ordered nothing;
  `:over`, no process of the start runs, or a person gave it up; `:lost`, its node lost its store, so only
  `HostSeats.word/2` ends it here. `earlier` is why the end before this one did not end the agent, as in the
  `doubt` of a row: `["refused", reason]`, `["left", tries, reason]` or `["passed", what]`; else nil.
  """
  @type stopped :: %{end: :ordered | :on_its_way | :over | :lost, earlier: [term] | nil}

  @doc """
  `HostSeats.stop/3` on `link`, that of the start's host, for a parent or a person, and the cue. The answer is
  read in the transaction that writes the end. After `:unknown` it may be ordered, and asking again is safe.
  """
  @spec stop(GenServer.server(), pos_integer, :after_messages | :now, notify) ::
          {:ok, stopped} | {:refused, term} | {:unknown, term}
  def stop(link, id, how, notify) do
    # The link runs the function in its own process. An alias takes no answer that comes after this call.
    ref = :erlang.alias([:reply])

    answer =
      Link.write(link, fn db ->
        row = HostSeats.get(db, id)
        orders = HostSeats.stop(db, id, how)
        Kernel.send(ref, {ref, row, stopped(row, orders)})
        orders
      end)

    :erlang.unalias(ref)

    said =
      receive do
        {^ref, row, stopped} -> {row, stopped}
      after
        0 -> nil
      end

    case {answer, said} do
      {{:ok, _}, {row, stopped}} ->
        cue(notify, row)
        {:ok, stopped}

      {{:ok, _}, nil} ->
        {:unknown, :no_answer}

      {refused_or_unknown, _} ->
        refused_or_unknown
    end
  end

  defp stopped(row, [_]) do
    earlier = if HostSeats.back?(row), do: JSON.decode!(row.doubt)
    %{end: :ordered, earlier: earlier}
  end

  defp stopped(%{state: "ordered", lost: true}, []), do: %{end: :lost, earlier: nil}
  defp stopped(%{state: "ordered"}, []), do: %{end: :on_its_way, earlier: nil}
  defp stopped(_row, []), do: %{end: :over, earlier: nil}

  # `stuck` of a start that is over, and whose end is known.
  defp waits?(db, row, kinds) do
    row.state == "over" and row.stuck != nil and hd(JSON.decode!(row.stuck)) in kinds and
      Starts.get(db, row.id).ended != nil
  end

  # `fun` answers the columns to set, in the transaction that sets them.
  defp act(db, id, notify, fun) do
    answer =
      Store.transaction(
        db,
        fn ->
          with %{} = row <- HostSeats.get(db, id) || {:refused, {:no_start, id}},
               {:ok, fields} <- fun.(row) do
            Store.update(db, "host_seats", id, fields)
            {:ok, HostSeats.get(db, id)}
          end
        end,
        named_by: fun
      )

    with {:ok, row} <- answer do
      cue(notify, row)
      answer
    end
  end

  defp cue(notify, row), do: notify.(%{topic: "host_agents:#{row.host}", ids: [row.agent]})
end
