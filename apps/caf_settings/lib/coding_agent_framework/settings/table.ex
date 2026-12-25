defmodule CodingAgentFramework.Settings.Table do
  @moduledoc """
  The table `settings_answers`, in the file that has the declarations (F-895): each running
  session's answers to the newest one. `Settings` is its one writer.

  One row per host and agent: the `account` and `started_at` of the start it judged; `rev`, the
  declaration; `answers`, `Settings.Judge`'s as an Erlang term, NULL while it is judged; `live`
  (JSON), each live key's value the session last showed, `since` when and `by` what (`launch`,
  `start` or the post's id), which is evidence and never an answer; and `judged_at` (ms).

  A row of an older `rev` reads `:judging`. A reader that has the agent's row compares
  `started_at` too: an answer to an earlier start says nothing of this one.
  """

  alias CodingAgentFramework.Accounts.Declared
  alias CodingAgentFramework.Settings.Judge
  alias CodingAgentFramework.Store

  @table "settings_answers"
  @schema """
  CREATE TABLE IF NOT EXISTS settings_answers (
    host TEXT NOT NULL,
    agent TEXT NOT NULL,
    account TEXT NOT NULL,
    started_at INTEGER NOT NULL,
    rev INTEGER NOT NULL,
    answers BLOB,
    live TEXT NOT NULL,
    judged_at INTEGER NOT NULL,
    PRIMARY KEY (host, agent)
  );
  """
  @columns [:agent, :account, :started_at, :rev, :answers, :live, :judged_at]

  @type at :: Declared.at()
  @type row :: %{
          account: String.t(),
          started_at: integer,
          rev: pos_integer,
          answers: [Judge.answer()] | :judging,
          live: map,
          judged_at: integer
        }

  @doc """
  Each judged agent's row, by name.

      iex> at = %{db: Path.join(CodingAgentFramework.TestHost.test_dir(), "answers.db"), host: "ws"}
      iex> {:ok, _} = CodingAgentFramework.Accounts.Declared.start(at, %{}, %{}, 1)
      iex> CodingAgentFramework.Settings.Table.answers(at)
      {:ok, %{}}
  """
  @spec answers(at) :: {:ok, %{String.t() => row}} | {:refused, {:sqlite, term}}
  def answers(at) do
    Store.read_only(at.db, @table, %{}, fn db ->
      rev = Declared.rev(db, at.host)

      for {name, row} <- rows(db, at.host), into: %{} do
        {name, if(row.rev == rev, do: row, else: %{row | answers: :judging})}
      end
    end)
  end

  @doc """
  Stores the `judged` rows of a pass for `rev` and drops those of agents not `running`, all or
  nothing. Answers the agents whose answers changed, or `{:ok, :replaced}`, with nothing stored,
  when a newer declaration came meanwhile: an older one is never told applied.
  """
  @spec put(at, pos_integer, [String.t()], %{String.t() => map}) ::
          {:ok, [String.t()] | :replaced} | {:refused, {:sqlite, term}}
  def put(at, rev, running, judged) do
    write = fn db ->
      if Declared.rev(db, at.host) == rev do
        old = rows(db, at.host)
        gone = Map.keys(old) -- running

        for name <- gone,
            do: Store.query(db, "DELETE FROM #{@table} WHERE #{own()}", [at.host, name])

        changed = for {name, new} <- judged, save(db, at.host, name, old[name], new), do: name
        gone ++ changed
      else
        :replaced
      end
    end

    Store.write(at.db, @schema, write, wait: Store.busy_bound())
  end

  # The same answers are not written again. What a start showed holds for that start alone.
  defp save(db, host, name, old, new) do
    same_start? = old != nil and old.started_at == new.started_at
    live = Map.merge(if(same_start?, do: old.live, else: %{}), new.live)
    new = %{new | live: live}

    # A row taken back has no time: its change is not cued yet, also when it is judged still.
    if old == nil or old.judged_at == 0 or
         Map.delete(old, :judged_at) != Map.delete(new, :judged_at) do
      blob = if new.answers != :judging, do: {:blob, :erlang.term_to_binary(new.answers)}
      fields = Map.to_list(%{new | answers: blob, live: JSON.encode!(live)})
      Store.upsert(db, @table, [host: host, agent: name] ++ fields)
      true
    end
  end

  @doc """
  Takes back every `applied` that `account`'s `settings.json` gave one of `keys`, inside the
  write that says the file no longer holds it (`LiveKeys.store/4`): no session reads applied
  while its key is set back or contested. One whose own launch file has the value stays. The
  row's `judged_at` is 0 until the pass judges it again, and `put/4` then names its agent.
  """
  @spec take_back(Store.db(), String.t(), String.t(), [String.t()]) :: :ok
  def take_back(db, host, account, keys) do
    Store.query(db, @schema, [])

    for {name, %{account: ^account, answers: [_ | _] = answers}} <- rows(db, host),
        Enum.any?(answers, &by_file?(&1, keys)) do
      Store.query(db, "UPDATE #{@table} SET answers = NULL, judged_at = 0 WHERE #{own()}", [
        host,
        name
      ])
    end

    :ok
  end

  defp by_file?({:applied, _keys, {:launch, _}}, _), do: false
  defp by_file?({:applied, applied, _how}, keys), do: Enum.any?(applied, &(&1 in keys))
  defp by_file?(_answer, _keys), do: false

  defp own, do: "host = ?1 AND agent = ?2"

  defp rows(db, host) do
    for r <- Store.select(db, @table, @columns, "host = ?1", [host]), into: %{} do
      answers = if r.answers, do: :erlang.binary_to_term(r.answers), else: :judging

      {r.agent,
       r |> Map.delete(:agent) |> Map.merge(%{answers: answers, live: JSON.decode!(r.live)})}
    end
  end
end
