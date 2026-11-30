defmodule CodingAgentFramework.Refusals do
  @moduledoc """
  Each tool call Claude Code's permission check refused, as one row the operator sees
  (`docs/design.md`, "Prompts", F-381): a `deny` rule's, a mode's that refuses (don't ask), and
  the auto mode classifier's. It is the first half of the operator's allow from the panel; the
  allow itself is not here.

  **Where a refusal shows** (Claude Code 2.1.322; the bundle's lines are in
  `docs/build-notes/F-381.md`). No hook fires for a call a rule or a mode refused: the
  `PermissionDenied` hook fires only for the classifier's, and `PostToolUse` and
  `PostToolUseFailure` not at all, since the call never runs. Every refusal is in the
  session's transcript: a user line with the call's error result and its `toolDenialKind`.
  So the source is the transcript's fold (`CodingAgentFramework.Transcripts.Fold`'s
  `refusals`), read on each `transcripts` cue, for every agent whatever its kind, and its
  subagents.

  **The framework's own deny is not one.** A hook's deny reads `permission-rule` in the
  transcript too. A call whose `PreToolUse` hold the app's callback answered `deny`, or whose
  `PermissionRequest` hold an answer denied, is the framework's, told by `Intake`'s row of that
  session and call (`Intake.Table.denied/5`). That row has its decision from `deciding` on,
  before the response goes (`Hold.tla`), so before Claude Code writes the result the fold
  reads. Such a call is written `own` and never read.

  **A row** is `%{refusal_id, agent, subagent, account, session_id, tool_use_id, tool_name,
  tool_input, tool_input_cut, reason, kind, at}`: `refusal_id` is
  `"refusal:<account>:<session>:<tool_use_id>"`, stable across a restart and a fold read
  again; `agent` the agent whose session it is (nil for a session no agent row names);
  `subagent` Claude Code's subagent's id when one made the call; `tool_input` the call's input
  as JSON, cut at `tool_input_bound:` bytes on a character's boundary (16 KiB by default, as a
  permission prompt's, F-345), `tool_input_cut` true when it was cut, both nil when the fold
  did not read the call (a bounded first read began after it); `reason` the text the agent
  read; `kind` Claude Code's own `toolDenialKind` (`permission-rule`, `automode-blocked`,
  `automode-unavailable`, `automode-parsing-error`); `at` ms.

      {:ok, [%{kind: "permission-rule", tool_name: "Bash", tool_input: ~s({"command":"rm x"}),
               reason: "Permission to use Bash with command rm x has been denied."}]} =
        Refusals.read(refusals, agent: "app-unit")

  Each row it adds is cued once, `%{topic: "refusals:<host>", ids: refusal_ids}`.
  """

  use GenServer

  alias CodingAgentFramework.{Intake, Transcripts}
  alias CodingAgentFramework.Refusals.Table
  alias CodingAgentFramework.Sessions.Agents

  @timeout 5_000
  @tool_input_bound 16_384
  @page 200
  @default_page 50

  @type row :: %{
          refusal_id: String.t(),
          agent: String.t() | nil,
          subagent: String.t() | nil,
          account: String.t(),
          session_id: String.t(),
          tool_use_id: String.t(),
          tool_name: String.t() | nil,
          tool_input: String.t() | nil,
          tool_input_cut: boolean | nil,
          reason: String.t() | nil,
          kind: String.t(),
          at: integer
        }

  @doc """
  Starts the refusals of one host. Options: `host:`, `db:` (its own file), `transcripts_db:`,
  `intake_db:` and `sessions_db:` (the files it reads), and optionally `notify:` (a function of
  one cue), `tool_input_bound:` (bytes, #{@tool_input_bound} by default) and `name:` (for the
  embedding app's tree; the library looks up no name). At its start it reads every fold of the
  host, so a refusal made while it was down is a row then.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "The topics of the cues it writes (`CodingAgentFramework.Cues`): `refusals:<host>`."
  @spec writes() :: [String.t()]
  def writes, do: ~w(refusals:*)

  @doc "What it reads, for `Cues`: the transcripts' cues, each a read of the rows they name."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(transcripts), cue: &cue/2}

  @doc "Hands it a transcripts' cue. Answers `:ok` at once."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(refusals, cue), do: GenServer.cast(refusals, {:cue, cue})

  @doc """
  The refusals, newest first, within `filter`: `limit:` (1 to #{@page}, #{@default_page} by
  default) and `agent:` (that agent's). Answers `{:ok, rows}`, `{:refused, {:bad, key}}`, or
  `{:unknown, reason}`.
  """
  @spec read(GenServer.server(), keyword, keyword) ::
          {:ok, [row]} | {:refused, term} | {:unknown, term}
  def read(refusals, filter \\ [], opts \\ []) do
    with {:ok, limit, agent} <- check(filter), do: call(refusals, {:read, limit, agent}, opts)
  end

  defp check(filter) do
    case Keyword.keyword?(filter) && Keyword.split(filter, [:limit, :agent]) do
      {kept, []} ->
        limit = Keyword.get(kept, :limit, @default_page)
        agent = Keyword.get(kept, :agent)

        cond do
          not (is_integer(limit) and limit in 1..@page) -> {:refused, {:bad, :limit}}
          not (is_nil(agent) or is_binary(agent)) -> {:refused, {:bad, :agent}}
          true -> {:ok, limit, agent}
        end

      {_, [{key, _} | _]} ->
        {:refused, {:bad, key}}

      false ->
        {:refused, {:bad, :filter}}
    end
  end

  defp call(refusals, request, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    GenServer.call(refusals, request, timeout)
  catch
    :exit, {:noproc, _} -> {:refused, :no_refusals}
    :exit, {:timeout, _} -> {:unknown, {:timeout, Keyword.get(opts, :timeout, @timeout)}}
    :exit, {reason, _} -> {:unknown, {:exit, reason}}
  end

  @impl true
  def init(opts) do
    host = Keyword.fetch!(opts, :host)

    with {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)),
         {:ok, tdb} <- Transcripts.Table.open(Keyword.fetch!(opts, :transcripts_db)),
         {:ok, idb} <- Intake.Table.open(Keyword.fetch!(opts, :intake_db)),
         {:ok, agents} <- Agents.open(Keyword.fetch!(opts, :sessions_db), host) do
      s = %{
        host: host,
        db: db,
        tdb: tdb,
        idb: idb,
        agents: agents,
        notify: Keyword.get(opts, :notify, fn _ -> :ok end),
        bound: Keyword.get(opts, :tool_input_bound, @tool_input_bound)
      }

      {:ok, s, {:continue, :all}}
    else
      {:refused, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:all, s), do: {:noreply, take(s, :all)}

  @impl true
  def handle_cast({:cue, %{topic: topic} = cue}, s) do
    case String.split(topic, ":") do
      ["transcripts", host, _account] when host == s.host ->
        ids = Map.get(cue, :ids)
        {:noreply, take(s, if(is_list(ids), do: ids, else: :all))}

      _ ->
        {:noreply, s}
    end
  end

  def handle_cast({:cue, _cue}, s), do: {:noreply, s}

  @impl true
  def handle_call({:read, limit, nil}, _from, s),
    do: {:reply, {:ok, Table.newest(s.db, s.host, limit, nil)}, s}

  def handle_call({:read, limit, name}, _from, s) do
    agent =
      case Agents.get(s.agents, name) do
        %{} = row -> {name, row.account, row.session_id}
        nil -> {name, nil, nil}
      end

    {:reply, {:ok, Table.newest(s.db, s.host, limit, agent)}, s}
  end

  # Every refusal of the rows the cue names becomes a row once; the framework's own are kept,
  # `own`, so no later read takes one for a refusal.
  defp take(s, ids) do
    names = Map.new(Agents.rows(s.agents), &{{&1.account, &1.session_id}, &1.name})

    rows =
      for %{account: account, session_id: sid, refusals: refusals} <-
            Transcripts.Table.refusals(s.tdb, s.host, ids),
          own = Intake.Table.denied(s.idb, s.host, account, sid, Enum.map(refusals, & &1.id)),
          r <- refusals,
          do: row(s, account, sid, names[{account, sid}], r, MapSet.member?(own, r.id))

    case Table.add(s.db, s.host, rows, System.os_time(:millisecond)) do
      [] -> :ok
      added -> s.notify.(%{topic: "refusals:#{s.host}", ids: added})
    end

    s
  end

  defp row(s, account, sid, agent, r, own) do
    {input, cut} =
      case r.tool_input do
        nil -> {nil, nil}
        json when byte_size(json) <= s.bound -> {json, r.tool_input_cut}
        json -> {Transcripts.Fold.cut(json, s.bound), true}
      end

    %{
      refusal_id: "refusal:#{account}:#{sid}:#{r.id}",
      account: account,
      session_id: sid,
      tool_use_id: r.id,
      agent: agent,
      subagent: r.agent,
      tool_name: r.tool_name,
      tool_input: input,
      tool_input_cut: cut,
      reason: r.reason,
      kind: r.kind,
      at: r.at,
      own: own
    }
  end
end
