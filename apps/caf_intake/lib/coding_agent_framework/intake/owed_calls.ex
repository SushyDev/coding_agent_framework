defmodule CodingAgentFramework.Intake.OwedCalls do
  @moduledoc """
  The calls whose row is not in `Intake`'s table, in a file beside the store (F-1031;
  `docs/design.md`, "Intake"; `model/tla/Menu.tla`'s `Owes`). A busy store has a hook answered
  before its row is written (F-805), so a call's menu can stand while no row says that the call
  exists. Whoever reads a session's calls looks here first, and then in the table.

  An entry is a map with string keys:

    - `"account"` and `"session"`, whose call it is;
    - `"agent"`, a subagent's id, or nil for the main agent, and `"prompt"`, its turn;
    - `"key"`, the row's key (`Intake.Event`), and `"at"`, when the post came, in wall-clock ms;
    - `"after"`, the table's last row at that time;
    - `"state"`: `"owed"` while the row is still to be written, `"lost"` when it never will be.

  It has no text of the call. The key of a request with no `tool_use_id` is a hash of its body, as in
  the table.

  `Intake` is the file's one writer. It writes the file whole under another name and renames it, so a
  reader sees one version or the next. No file means that nothing is owed. The file is not synced to
  the disk: after a power cut no menu stands.
  """

  alias CodingAgentFramework.Intake.Event

  @type entry :: %{String.t() => String.t() | integer | nil}

  @fields ~w(account agent after at key prompt session state)

  @doc """
  The file of `host`'s entries beside the store at `db`. Several hosts may share one store, and
  each host's `Intake` writes its own.

      iex> CodingAgentFramework.Intake.OwedCalls.path("/h/caf.db", "laptop")
      "/h/caf.db-owed-laptop"
      iex> CodingAgentFramework.Intake.OwedCalls.path("/h/caf.db", "a/b")
      "/h/caf.db-owed-a%2Fb"
  """
  @spec path(String.t(), String.t()) :: String.t()
  def path(db, host), do: db <> "-owed-" <> URI.encode(host, &URI.char_unreserved?/1)

  @doc """
  The entries in the file at `path`, none when there is no file. A file that can't be read, or
  whose content is none of `Intake`'s, answers `{:unknown, reason}`.

      iex> CodingAgentFramework.Intake.OwedCalls.read("/none/caf.db-owed-laptop")
      {:ok, []}
  """
  @spec read(String.t()) :: {:ok, [entry]} | {:unknown, term}
  def read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, entries} when is_list(entries) <- JSON.decode(text),
         true <- Enum.all?(entries, &entry?/1) do
      {:ok, entries}
    else
      {:error, reason} when reason in [:enoent, :enotdir] -> {:ok, []}
      {:error, reason} when is_atom(reason) -> {:unknown, {path, reason}}
      _other -> {:unknown, {path, :not_entries}}
    end
  end

  defp entry?(%{"state" => state} = entry) when state in ["owed", "lost"],
    do: Enum.sort(Map.keys(entry)) == Enum.sort(@fields)

  defp entry?(_entry), do: false

  @doc """
  Writes `entries` as the whole file at `path`, for its owner alone. With no entry the file goes.
  """
  @spec write(String.t(), [entry]) :: :ok | {:unknown, term}
  def write(path, []) do
    case File.rm(path) do
      {:error, reason} when reason != :enoent -> {:unknown, {path, reason}}
      _gone -> :ok
    end
  end

  def write(path, entries) do
    tmp = path <> ".tmp"

    with {:error, reason} <- put(tmp, path, JSON.encode_to_iodata!(entries)) do
      _ = File.rm(tmp)
      {:unknown, {path, reason}}
    end
  end

  # The mode is set before a word is in the file.
  defp put(tmp, path, text) do
    with :ok <- File.write(tmp, ""),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, text),
         do: File.rename(tmp, path)
  end

  @doc """
  Puts the file at `path` aside, under the name answered, so a person can look at it.
  """
  @spec set_aside(String.t()) :: {:ok, String.t()} | {:unknown, term}
  def set_aside(path) do
    aside = path <> ".unread"

    case File.rename(path, aside) do
      :ok -> {:ok, aside}
      {:error, reason} -> {:unknown, {path, reason}}
    end
  end

  @doc """
  The entry of a post of `row` (`Intake.Event`) that came at `at`, when its table's last row was
  `last`, or nil for a post that is no call and no request. Claude Code posts a request with no
  `tool_use_id` (F-994), whose row names no event and no session: they are read from its body.

      iex> row = %{event: "PreToolUse", session_id: "s", key: "PreToolUse:s:t", prompt_id: "p"}
      iex> entry = CodingAgentFramework.Intake.OwedCalls.entry("work", row, 5, 9)
      iex> {entry["key"], entry["agent"], entry["prompt"], entry["state"]}
      {"PreToolUse:s:t", nil, "p", "owed"}
      iex> CodingAgentFramework.Intake.OwedCalls.entry("work", %{row | event: "Stop"}, 5, 9)
      nil
  """
  @spec entry(String.t(), map, integer, integer) :: entry | nil
  def entry(account, row, at, last) do
    with %{event: event} = row when event in ["PreToolUse", "PermissionRequest"] <- named(row) do
      %{
        "account" => account,
        "session" => row.session_id,
        "agent" => row[:agent_id],
        "prompt" => row[:prompt_id],
        "key" => row.key,
        "at" => at,
        "after" => last,
        "state" => "owed"
      }
    else
      _other -> nil
    end
  end

  # The key stays the row's own: `Intake` takes the entry out by it.
  defp named(%{data: "" <> body} = row) do
    case Event.unnamed(body) do
      {:ok, post, request} ->
        ids = %{agent_id: text(post["agent_id"]), prompt_id: text(post["prompt_id"])}
        row |> Map.merge(Map.take(request, [:event, :session_id])) |> Map.merge(ids)

      :error ->
        row
    end
  end

  defp named(row), do: row

  defp text("" <> _ = id) when id != "", do: id
  defp text(_none), do: nil
end
