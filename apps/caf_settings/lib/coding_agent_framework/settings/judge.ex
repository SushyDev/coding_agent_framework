defmodule CodingAgentFramework.Settings.Judge do
  @moduledoc """
  What a running session does with the newest declared settings (F-895, `Judge` in
  `model/tla/LiveSettings.tla`). Pure: `Settings` reads the files and the rows.

  A session has a list of answers, one per group of keys:

    * `{:applied, keys, evidence}`: it runs the declared values. The evidence is `{:launch, at}`,
      its own launch file has them; `{:start, at}`, it began after they were written; or
      `{:post, id, at}`, it posted a `ConfigChange` after they were written;
    * `{:waits_for_start, [{key, why}]}`: `:in_launch_file`, `:not_recorded` (not on the live
      list), `{:symlink, path}`, or `:not_declared`: its launch file has a key declared no more;
    * `{:overridden, [{key, path, by}]}`: another value wins and a restart does not help. `by` is
      `:launch_options` (the agent's own), `:project` or `:contested`;
    * `{:unknown, why}`: `:not_recorded_at_start`, `:no_read_back` at the deadline, `{:release, r}`
      for a release the live list was not recorded on (nil when the row has none), `:other_hook`,
      which may block the reload, `{:not_declared, key}` for a key taken out of the account's
      file with no later post or start, or why that file was not written.

  A written file alone is never `applied`.
  """

  alias CodingAgentFramework.Accounts.LiveKeys

  @type answer ::
          {:applied, [String.t()], {:launch | :start, integer} | {:post, integer, integer}}
          | {:waits_for_start, [{String.t(), term}]}
          | {:overridden, [{String.t(), String.t(), atom}]}
          | {:unknown, term}

  @typedoc """
  An account as it is after its last compare: the `declared` settings of the session's kind, the
  `live` ones among them, their `rows`, the `removed` keys (`LiveKeys.removed/1`), `skipped` (why its `settings.json` was not written, or
  nil) and that file's `path`.
  """
  @type account :: %{
          rev: pos_integer,
          declared_at: integer,
          declared: map,
          live: map,
          rows: LiveKeys.rows(),
          removed: %{String.t() => integer},
          skipped: term,
          path: String.t()
        }

  @typedoc """
  A session: `launched` is `Sessions.Agents.launch_settings/1`'s answer, `launch_file` its own
  file, `project` each key its folder's settings files set with the file's path, `other_hook`
  whether a file of the person's names a `ConfigChange` hook, and `posts` its posts for the
  account's file, oldest first.
  """
  @type session :: %{
          launched: {:ok, map} | {:unknown, term},
          launch_file: String.t(),
          started_at: integer,
          release: String.t() | nil,
          project: %{String.t() => String.t()},
          other_hook: boolean,
          posts: [%{id: integer, at: integer}]
        }

  @doc """
  The session's answers at `now` (ms), or `{:judging, until}` while a key of its waits for a post
  that may still come within `deadline` ms.

      iex> account = %{rev: 1, declared_at: 5, declared: %{"autoCompactWindow" => 200_000},
      ...>   live: %{}, rows: %{}, removed: %{}, skipped: nil, path: "/a/settings.json"}
      iex> record = %{values: %{"autoCompactWindow" => 300_000}, own: [], covers: :all}
      iex> session = %{launched: {:ok, record}, launch_file: "/a/m.json", started_at: 1,
      ...>   release: "2.1.354", project: %{}, other_hook: false, posts: []}
      iex> CodingAgentFramework.Settings.Judge.session(session, account, 9, 60_000)
      {:ok, [{:waits_for_start, [{"autoCompactWindow", :not_recorded}]}]}
  """
  @spec session(session, account, integer, pos_integer) ::
          {:ok, [answer]} | {:judging, integer}
  def session(%{launched: {:unknown, why}}, _account, _now, _deadline),
    do: {:ok, [{:unknown, why}]}

  def session(%{launched: {:ok, record}} = s, account, now, deadline) do
    found =
      for({key, value} <- Enum.sort(account.declared), do: key(key, value, record, s, account)) ++
        dropped(record, s, account)

    case for {:pending, since, _} <- found, since + deadline > now, do: since + deadline do
      [] -> {:ok, group(found)}
      ends -> {:judging, Enum.max(ends)}
    end
  end

  defp key(key, value, record, s, account) do
    live? = is_map_key(account.live, key)

    cond do
      key in record.own -> {:overridden, {key, s.launch_file, :launch_options}}
      Map.fetch(record.values, key) == {:ok, value} -> {:applied, key, {:launch, s.started_at}}
      live? and is_map_key(record.values, key) -> {:waits, {key, :in_launch_file}}
      live? -> in_file(key, value, s, account)
      # A record of the first form names the live keys alone.
      record.covers == :live and key not in LiveKeys.keys() -> {:unknown, :not_recorded_at_start}
      key in LiveKeys.keys() -> {:waits, {key, :in_launch_file}}
      true -> {:waits, {key, :not_recorded}}
    end
  end

  # A key no longer declared: said only while the session may still run the old value.
  defp dropped(record, s, account) do
    gone = Enum.flat_map([record.values, account.rows, account.removed], &Map.keys/1)

    # A record of the first form cannot say whether another key was there.
    for key <- Enum.uniq(gone) -- (Map.keys(account.declared) ++ record.own) do
      cond do
        is_map_key(record.values, key) -> {:waits, {key, :not_declared}}
        is_map_key(s.project, key) -> :clear
        at = account.removed[key] -> gone(key, evidence(key, s, at, account))
        true -> {:pending, account.declared_at, {:not_declared, key}}
      end
    end ++
      if(record.covers == :live, do: [{:unknown, :not_recorded_at_start}], else: [])
  end

  defp gone(_key, {:applied, _, _}), do: :clear
  defp gone(key, {:pending, since, _}), do: {:pending, since, {:not_declared, key}}
  defp gone(_key, unknown), do: unknown

  # The launch file has no such key, so the project's file wins, then the account's.
  defp in_file(key, value, s, account) do
    row = account.rows[key]

    cond do
      match?({:symlink, _}, account.skipped) -> {:waits, {key, account.skipped}}
      path = s.project[key] -> {:overridden, {key, path, :project}}
      row && row.state == :contested -> {:overridden, {key, account.path, :contested}}
      match?({:file_busy, _}, account.skipped) -> {:unknown, :file_busy}
      account.skipped != nil -> {:unknown, account.skipped}
      written?(row, value, account.rev) -> evidence(key, s, row.written_at, account)
      true -> {:pending, max(account.declared_at, s.started_at), :no_read_back}
    end
  end

  # The row answers this declaration: an older one's write is no evidence.
  defp written?(row, value, rev),
    do: match?(%{state: :written, value: ^value, rev: ^rev}, row)

  defp evidence(key, s, written_at, account) do
    post = Enum.find(s.posts, &(&1.at > written_at))

    cond do
      s.started_at > written_at -> {:applied, key, {:start, s.started_at}}
      s.release not in LiveKeys.releases() -> {:unknown, {:release, s.release}}
      s.other_hook -> {:unknown, :other_hook}
      post -> {:applied, key, {:post, post.id, post.at}}
      true -> {:pending, max(account.declared_at, written_at), :no_read_back}
    end
  end

  defp group(found) do
    applied =
      Enum.group_by(for({:applied, k, how} <- found, do: {how, k}), &elem(&1, 0), &elem(&1, 1))

    unknown =
      for({:unknown, why} <- found, do: why) ++ for {:pending, _, why} <- found, do: why

    for({how, keys} <- applied, do: {:applied, keys, how}) ++
      some(:waits_for_start, for({:waits, one} <- found, do: one)) ++
      some(:overridden, for({:overridden, one} <- found, do: one)) ++
      for why <- Enum.uniq(unknown), do: {:unknown, why}
  end

  defp some(_name, []), do: []
  defp some(name, list), do: [{name, list}]
end
