defmodule CodingAgentFramework.Refusals.OnceEnds do
  @moduledoc """
  Reads how each call ended that took a person's one-time allow on another host's node (F-891,
  `model/tla/Intake.tla`'s closed tool hook, rules 5 to 7), and settles the grant in
  `CodingAgentFramework.Intake.Once`. It runs on a node only.

  A node cannot know that its allow arrived: the hook may have given up before. What says so is the
  call's result line in the agent's transcript, or in its subagent's:

  | The line | The grant |
  |---|---|
  | A kind of `Transcripts.Fold.refused_kinds/0`: a rule, a hook or the classifier refused it | Free again: the call never ran |
  | No denial kind | Used |
  | Any other kind. A person's reject is also written for a tool that ran | Unknown |
  | None yet, and the process that made the call lives | Held: the line will come |
  | None, and that process is gone. A line that a resume wrote is none | Unknown |

  The process is read before the file, so a line that it wrote at its end is not missed.

  An unknown grant stays gone, and the person is told: its state and the fact `allow_unknown` for
  the instance are one commit, the one `write:` runs its function in
  (`CodingAgentFramework.Link.Node.write/2`). The fact's body names the grant (`grant`), the
  `account`, the `session`, the `call` and its `tool`, and never the call's input.

  It reads at its start and at each cue of `Intake`, and while a grant is held again every
  `every:` ms. A file or a store that cannot be read settles nothing. A write that is refused is
  tried again at each of these reads, and logged once for each grant.

  The hook's own refusal, by exit code 2 or a JSON deny, is written as `permission-rule`, in a
  subagent's transcript too. `apps/caf_real/test/cli_closed_hook_test.exs` recorded it from the
  real Claude Code, and `docs/build-notes/F-891.md` has the readings.

      {:ok, ends} = Refusals.OnceEnds.start_link(db: "/srv/caf-node/node.db", agents: agents,
        config_dir: &Accounts.config_dir(accounts, &1), transcripts: transcripts,
        write: &Link.Node.write(node, &1), settled: fn -> Intake.once_settled(intake) end)
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Intake.{Once, Table}
  alias CodingAgentFramework.Sessions.Agents
  alias CodingAgentFramework.Store.{Queued, Skip}
  alias CodingAgentFramework.Transcripts
  alias CodingAgentFramework.Transcripts.Fold

  @every 500
  @chunk 1_048_576
  @timeout 5_000

  @doc """
  Starts it. Options: `db:`, the node's store; `agents:`, its agents' rows; `config_dir:`, a
  function of an account's name that answers `{:ok, dir}`; `transcripts:`; `write:`, a function of
  a function of the node's store that answers facts, which runs it in one transaction and answers
  `{:ok, numbers}` or why not; `settled:`, called after a grant was settled; and optionally
  `every:` (ms, #{@every} by default).
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "What it reads, for `Cues`: `intake`."
  @spec reads() :: %{topics: [String.t()], cue: (pid, map -> :ok)}
  def reads, do: %{topics: ~w(intake), cue: &cue/2}

  @doc "Asks for a read without waiting for it. Answers `:ok` at once."
  @spec cue(pid, map) :: :ok
  def cue(ends, _cue) do
    send(ends, :read)
    :ok
  end

  @doc """
  What a call's result line says of the grant it took: `kind` is the line's `toolDenialKind`, or nil.

      iex> alias CodingAgentFramework.Refusals.OnceEnds
      iex> for kind <- [nil, "permission-rule", "user-rejected"], do: OnceEnds.outcome(kind)
      [:used, :free, :unknown]
  """
  @spec outcome(String.t() | nil) :: :free | :used | :unknown
  def outcome(nil), do: :used
  def outcome(kind), do: if(kind in Fold.refused_kinds(), do: :free, else: :unknown)

  @impl true
  def init(opts) do
    with {:ok, db} <- Table.open(Keyword.fetch!(opts, :db)) do
      given = Map.new(~w(agents config_dir transcripts write settled)a, &{&1, opts[&1]})

      own = %{
        db: db,
        every: Keyword.get(opts, :every, @every),
        timer: nil,
        held: true,
        places: %{},
        warned: MapSet.new()
      }

      {:ok, Map.merge(given, own), {:continue, :read}}
    else
      {_, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:read, s), do: {:noreply, read(s)}

  @impl true
  def handle_info(:read, s) do
    Queued.take(:read)
    {:noreply, read(s)}
  end

  defp read(s) do
    if s.timer, do: Process.cancel_timer(s.timer)
    s = Skip.tick(__MODULE__, s, &settle_all/1)
    %{s | timer: if(s.held, do: Process.send_after(self(), :read, s.every))}
  end

  # `places` keeps how far each held call's file was read. A restart reads it from its start.
  defp settle_all(s) do
    held = Once.held(s.db)
    keys = Enum.map(held, &{&1.id, &1.call})
    warned = MapSet.intersection(s.warned, MapSet.new(keys))
    s = %{s | places: Map.take(s.places, keys), warned: warned}
    s = Enum.reduce(held, s, &settle/2)
    %{s | held: Once.held(s.db) != []}
  end

  defp settle(take, s) do
    row =
      Enum.find(Agents.in_sessions(s.agents, [take.session_id]), &(&1.account == take.account))

    # A session that started again since the call was made has another process.
    again = if row && row.started_at > take.asked_at, do: row.started_at
    lives? = not Agents.free?(row) and again == nil

    case find(s, take, row) do
      {:line, kind, at} -> write(s, take, if(late?(at, again), do: :unknown, else: outcome(kind)))
      {:none, _place} when not lives? -> write(s, take, :unknown)
      {:none, place} -> put_in(s.places[{take.id, take.call}], place)
      :unread -> s
    end
  end

  # A resume writes a line for a call that was cut, which says nothing of it.
  defp late?(_at, nil), do: false
  defp late?(at, again), do: at == nil or at >= again

  defp find(s, take, row) do
    with %{cwd: "/" <> _ = cwd} <- row,
         {:ok, dir} <- s.config_dir.(take.account),
         {:ok, path} <- Transcripts.path(dir, cwd, take.session_id) do
      path = file(path, take.agent_id)
      lines(s, path, take.call, s.places[{take.id, take.call}] || %{offset: 0, seam: ""})
    else
      _ -> {:none, %{offset: 0, seam: ""}}
    end
  end

  defp file(path, nil), do: path

  defp file(path, agent),
    do: Path.join([Path.rootname(path, ".jsonl"), "subagents", "agent-#{agent}.jsonl"])

  defp lines(s, path, call, place) do
    case Transcripts.chunk(s.transcripts, path, place, max: @chunk, timeout: @timeout) do
      {:ok, chunk} ->
        place = %{offset: chunk.to, seam: chunk.seam}

        case Enum.find_value(String.split(chunk.bytes, "\n"), &result(&1, call)) do
          nil when chunk.at_end -> {:none, place}
          nil -> lines(s, path, call, place)
          line -> line
        end

      {:refused, :no_file} ->
        {:none, place}

      _ ->
        :unread
    end
  end

  # The line that holds the call's result: its kind and its time, or nil.
  defp result(line, call) do
    with true <- String.contains?(line, call),
         {:ok, %{"type" => "user", "message" => %{"content" => [_ | _] = blocks}} = e} <-
           JSON.decode(line),
         true <-
           Enum.any?(blocks, &match?(%{"type" => "tool_result", "tool_use_id" => ^call}, &1)) do
      {:line, e["toolDenialKind"], ms(e["timestamp"])}
    else
      _ -> nil
    end
  end

  defp ms(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> DateTime.to_unix(at, :millisecond)
      _ -> nil
    end
  end

  defp ms(_), do: nil

  defp write(s, take, outcome) do
    now = System.os_time(:millisecond)
    agent = Agents.by_session(s.agents, take.account, take.session_id) || ""

    body = %{
      "grant" => take.id,
      "account" => take.account,
      "session" => take.session_id,
      "call" => take.call,
      "tool" => take.tool_name
    }

    fact = %{agent: agent, kind: "allow_unknown", fence: 0, body: body}

    written =
      s.write.(fn db ->
        if Once.settle(db, take, outcome, now) and outcome == :unknown, do: [fact], else: []
      end)

    case written do
      {:ok, _numbers} ->
        s.settled.()
        s

      no ->
        warn(s, take, no)
    end
  end

  # Once for each held grant: a write that stays refused is tried every `every:` ms.
  defp warn(s, take, no) do
    key = {take.id, take.call}

    if key not in s.warned do
      Logger.warning(
        "the one-time allow #{take.id} is not settled yet, and is tried again: #{inspect(no)}"
      )
    end

    %{s | warned: MapSet.put(s.warned, key)}
  end
end
