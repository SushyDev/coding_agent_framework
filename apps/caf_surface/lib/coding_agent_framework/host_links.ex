defmodule CodingAgentFramework.HostLinks do
  @moduledoc """
  What an instance hands `CodingAgentFramework.Link.Hosts`, its last part, and what a person reads
  and does there (F-891). A pure module: the part is the tree's.

  **The callbacks.** `apply_fact/4`, `lost/3` and `passed/3` run in the process of one host's
  `Link`, inside the transaction that moves its cursor. They write to the store and call no other
  process: the parts hear of a change by its cue, after the commit. A fact goes by its kind. `login`
  and `accounts` are
  `CodingAgentFramework.Logins.Hosts`'. A tool `call`, and the outcome of the order `answer` to one, are
  `CodingAgentFramework.MCP.HostCalls`'. `run`, `run_over` and the outcome of an order `run` are
  `CodingAgentFramework.Runs.HostRuns`'. What a person is asked or told, `asked`, `over`
  and `allow_unknown`, and the outcome of the order `decide`, are
  `CodingAgentFramework.Prompts.Hosts`'. Every other is `CodingAgentFramework.HostSeats`', which moves
  the agent's start on and gives it to `CodingAgentFramework.Sessions.Hosts`. That one refuses a kind that it does not know.

  **The cues.** `links`, its `ids` the hosts' names, says that what `read/2` answers changed: a
  host's processes run or ended, a hello came or a connection ended, or the host is heard or
  unheard. The callbacks' own cues go out as they are.
  """

  alias CodingAgentFramework.{
    Acts,
    Host,
    HostReads,
    Hosts,
    HostSeats,
    Link,
    Logins,
    MCP,
    Prompts,
    Runs,
    Sessions,
    Store
  }

  @logins ~w(login accounts)
  @prompts ~w(asked over allow_unknown)
  @outcomes ~w(done refused unknown)
  @runs ~w(run run_over)

  @type answer :: {:ok, map} | {:refused, term} | {:unknown, term}
  @type row :: %{
          host: String.t(),
          state: Link.Hosts.state(),
          heard: answer | nil,
          link: answer | nil,
          dial: answer | nil
        }

  @doc """
  The hosts of a config's `hosts` that have a node, by name.

      iex> CodingAgentFramework.HostLinks.hosts(%{"box" => %{node: %{home: "/n"}}, "old" => %{}})
      ["box"]
  """
  @spec hosts(map) :: [String.t()]
  def hosts(declared), do: Enum.sort(for {host, %{node: _}} <- declared, do: host)

  @doc """
  The options of each host's `CodingAgentFramework.Link.Host`, from the config `c`, the path of the
  instance's store and its reaper. The netcat is the one of the pool module's profile, by its full
  path, and the socket is the one in the home that the host's entry names. `notify` gets each event
  of a host's processes as `{host, {part, event}}`, which `cue/1` reads. `answers` gives what a host's
  node may ask, by the host's name (`CodingAgentFramework.Link.Reads`). `heard` is the table that says which
  hosts are heard (`CodingAgentFramework.Link.Heard.table/0`).
  """
  @spec options(map, Path.t(), pid, (term -> any), (String.t() -> map), :ets.table()) ::
          [keyword]
  def options(c, path, reaper, notify, answers, heard) do
    for name <- hosts(c.hosts) do
      decl = Hosts.declare(c.hosts[name])

      [
        host: name,
        notify: &notify.({name, &1}),
        heard: [table: heard],
        link: [
          path: path,
          commit: c.commit,
          apply: &apply_fact(&1, c.workstation, name, &2),
          lost: &lost(&1, name, &2),
          passed: &passed(&1, name, &2)
        ],
        reads: [asks: HostReads.asks(), answers: answers.(name)],
        carrier: [
          host: decl.host,
          nc: Path.join(Host.caf_path(), "nc"),
          socket: Link.Listener.path(decl.node.home),
          reaper: reaper
        ]
      ]
    end
  end

  @doc "Writes what a node's fact changes, by its kind: the link's `apply:`. `own` is the workstation."
  @spec apply_fact(Store.db(), String.t(), String.t(), map) ::
          {:ok, [map], [map]} | {:refused, term}
  def apply_fact(db, own, host, %{kind: kind} = fact) when kind in @logins,
    do: Logins.Hosts.apply_fact(db, own, host, fact)

  def apply_fact(db, own, host, %{kind: kind, agent: agent, fence: fence} = fact)
      when own != host and (kind in ["call", "asked"] or kind in @runs) do
    case fence(db, host, agent) do
      now when is_integer(now) and now >= fence -> fenced(db, host, now, fact)
      _ -> {:refused, {:not_ordered, agent, fence}}
    end
  end

  def apply_fact(db, own, host, %{kind: kind} = fact) when own != host and kind in @prompts,
    do: Prompts.Hosts.apply_fact(db, host, fact)

  def apply_fact(db, own, host, %{kind: word, order: %{kind: "decide"} = order})
      when own != host and word in @outcomes,
      do: Prompts.Hosts.settle(db, host, order, word)

  def apply_fact(db, own, host, %{kind: word, order: %{kind: "answer"} = order})
      when own != host and word in @outcomes,
      do: MCP.HostCalls.settle(db, host, order, word)

  def apply_fact(db, own, host, %{kind: word, order: %{kind: "run"} = order})
      when own != host and word in @outcomes,
      do: Runs.HostRuns.settle(db, host, order)

  def apply_fact(db, own, host, fact), do: HostSeats.apply_fact(db, own, host, fact)

  # A fact of an agent whose fence is known here.
  defp fenced(db, host, now, %{kind: "call"} = fact),
    do: MCP.HostCalls.apply_fact(db, host, now, fact)

  defp fenced(db, host, _now, %{kind: "asked"} = fact),
    do: Prompts.Hosts.apply_fact(db, host, fact)

  defp fenced(db, host, now, fact), do: Runs.HostRuns.apply_fact(db, host, now, fact)

  @doc "The fence that the instance knows of an agent on `host`, or nil when none was ordered."
  @spec fence(Store.db(), String.t(), String.t()) :: integer | nil
  def fence(db, host, agent) do
    with %{fence: fence} <- Sessions.Hosts.agent(db, host, agent), do: fence
  end

  @doc "What a node's new store changes in the logins, the agents and their runs: the link's `lost:`."
  @spec lost(Store.db(), String.t(), [map]) :: {:ok, [map], [map]} | {:refused, term}
  def lost(db, host, orders) do
    # An open run's order is written again from its row.
    orders = Enum.reject(orders, &(&1.kind == "run"))
    {answers, orders} = Enum.split_with(orders, &(&1.kind == "answer"))
    orders = Enum.reject(orders, &(&1.kind == "decide"))
    # The lost store may have given the agent its answer, so each outcome is owed as a message.
    owed =
      for answer <- answers,
          {:ok, [], cues} = MCP.HostCalls.settle(db, host, answer, "unknown"),
          cue <- cues,
          do: cue

    with {:ok, first, cues} <- Logins.Hosts.lost(db, host),
         {:ok, then, more} <- HostSeats.lost(db, host, orders),
         {:ok, runs, []} <- Runs.HostRuns.lost(db, host) do
      prompts = Prompts.Hosts.gone(db, host)
      {:ok, first ++ then ++ runs, cues ++ more ++ Enum.uniq(owed) ++ prompts}
    end
  end

  @doc "What is not known any more once a person passed over a fact: the link's `passed:`."
  @spec passed(Store.db(), String.t(), map) :: {:ok, [map], [map], map}
  def passed(db, host, %{kind: kind} = fact) when kind in @logins,
    do: Logins.Hosts.passed(db, host, fact)

  def passed(db, host, %{kind: kind} = fact) when kind in @prompts,
    do: Prompts.Hosts.passed(db, host, fact)

  def passed(db, host, %{order: %{kind: "answer"} = order}) do
    {:ok, orders, cues} = MCP.HostCalls.settle(db, host, order, "unknown")
    {:ok, orders, cues, %{}}
  end

  def passed(_db, _host, %{order: %{kind: "run"}}), do: {:ok, [], [], %{}}

  def passed(db, host, %{order: %{kind: "decide"} = order}) do
    {:ok, orders, cues} = Prompts.Hosts.settle(db, host, order, "unknown")
    {:ok, orders, cues, %{}}
  end

  def passed(db, host, %{kind: "call"} = fact), do: MCP.HostCalls.passed(db, host, fact)

  def passed(db, host, %{kind: kind} = fact) when kind in @runs,
    do: Runs.HostRuns.passed(db, host, fact)

  def passed(db, host, fact), do: HostSeats.passed(db, host, fact)

  @doc """
  What a removal of `host` changes beside its seats, the `calls:` of
  `CodingAgentFramework.HostSeats.Removals.remove/3`: the calls and the runs of its agents are over, so each
  run's lease goes, and no request of theirs takes an answer. Answers the cues.
  """
  @spec removed(Store.db(), String.t()) :: [map]
  def removed(db, host),
    do:
      MCP.HostCalls.removed(db, host) ++
        Runs.HostRuns.removed(db, host) ++ Prompts.Hosts.gone(db, host)

  @doc "The topics of the cues that the links send."
  @spec writes() :: [String.t()]
  def writes, do: ~w(links host_agents:* host_calls:* host_prompts:* host_runs:*)

  @doc """
  The cue of an event of `CodingAgentFramework.Link.Hosts`, or nil for one that changes nothing a
  person reads. A row that was sent or taken is one of these.

      iex> CodingAgentFramework.HostLinks.cue({"box", :ended})
      %{topic: "links", ids: ["box"]}
      iex> CodingAgentFramework.HostLinks.cue({"box", {:link, :removed}})
      %{topic: "links", ids: ["box"]}
      iex> CodingAgentFramework.HostLinks.cue({"box", {:link, :started}})
      %{topic: "host_agents:box"}
      iex> CodingAgentFramework.HostLinks.cue({"box", {:link, {:took, 3}}})
      nil
  """
  @spec cue({String.t(), term}) :: map | nil
  def cue({_host, {:link, {:cue, cue}}}), do: cue

  # Only a process that ends between its commit and its cue can lose a cue, and the `Link` before this one may
  # have (`TrackerCue.tla`'s Started). So one cue for each start of it, and none at a hello: a link that flaps
  # ends no `Link`, and makes the `Tracker` read nothing.
  def cue({host, {:link, :started}}), do: %{topic: "host_agents:#{host}"}
  def cue({_host, {_part, :started}}), do: nil
  def cue({host, state}) when state in [:running, :ended], do: changed(host)
  def cue({host, {:heard, _}}), do: changed(host)
  def cue({host, {:link, {:state, _}}}), do: changed(host)
  def cue({host, {:link, event}}) when event in [:removed, :returned], do: changed(host)
  # The end of a connection, or of a dial that got none. Each has its reason.
  def cue({host, {:carrier, {:cut, _n, _reason, _wait}}}), do: changed(host)
  def cue(_event), do: nil

  defp changed(host), do: %{topic: "links", ids: [host]}

  @doc """
  The host whose starts an event may move on, or nil: its node told something of an agent, or is heard with a
  new hello (`CodingAgentFramework.HostSeats.Moves.look/2`). The cues of `Moves` itself do not come this way.

      iex> alias CodingAgentFramework.HostLinks
      iex> HostLinks.moves({"box", {:link, {:cue, %{topic: "host_agents:box", ids: ["app-fix"]}}}})
      "box"
      iex> HostLinks.moves({"box", {:link, {:state, :up}}})
      "box"
      iex> HostLinks.moves({"box", {:link, {:cue, %{topic: "logins:box"}}}})
      nil
  """
  @spec moves({String.t(), term}) :: String.t() | nil
  def moves({host, {:link, {:cue, %{topic: "host_agents:" <> _}}}}), do: host
  def moves({host, {:link, {:state, :up}}}), do: host
  def moves(_event), do: nil

  @doc """
  Each host's link, by name, as `CodingAgentFramework.host_links/1` answers it. It asks the hosts'
  processes one after the other, in the caller, and each has 5 s.
  """
  @spec read(GenServer.server()) :: {:ok, [row]} | {:refused, term} | {:unknown, term}
  def read(links) do
    with {:ok, states} <- Link.Hosts.read(links),
         do: {:ok, for({host, state} <- Enum.sort(states), do: row(links, host, state))}
  end

  defp row(links, host, :running) do
    ask = fn part, read ->
      with {:ok, pid} <- Link.Hosts.part(links, host, part), do: read.(pid)
    end

    %{
      host: host,
      state: :running,
      heard: ask.(:heard, &Link.Heard.read/1),
      link: ask.(:link, &Link.status/1),
      dial: ask.(:carrier, &Link.Carrier.status/1)
    }
  end

  defp row(_links, host, state), do: %{host: host, state: state, heard: nil, link: nil, dial: nil}

  @doc """
  Starts the ended processes of `host`'s link again, for `who`, as
  `CodingAgentFramework.start_host_link/3` says. `at` is the end it is for: the one a `restarts`
  prompt names, or `:now` for the one the host is at. When the host is at another end, it is refused
  with that one, `{:ended, last, at}`, and nothing starts (`model/tla/HostDown.tla`). The act is
  claimed first, for this one end: of two who ask at once, one is refused `{:claimed, by}`.
  """
  @spec start(GenServer.server(), GenServer.server(), String.t(), integer | :now, String.t()) ::
          {:ok, :running} | {:refused, term} | {:unknown, term}
  def start(links, acts, host, at, who) do
    with {:ok, at} <- ended(links, host, at),
         {:ok, act} <-
           Acts.claim(acts, who, "host:#{host}", %{ended_at: at}, :start_link, over: :settled) do
      answer = with :ok <- Link.Hosts.start(links, host, at), do: {:ok, :running}
      Acts.answered(acts, act, answer)
      answer
    end
  end

  @doc """
  Asks the `Link` of `host`, with `ask`: `CodingAgentFramework.Link.held/1`, `pass/3` or `passed/2`.
  """
  @spec ask(GenServer.server(), String.t(), (pid -> said)) :: said
        when said: {:ok, term} | {:refused, term} | {:unknown, term}
  def ask(links, host, ask),
    do: with({:ok, link} <- Link.Hosts.part(links, host, :link), do: ask.(link))

  @doc """
  Nil for a host that is heard. Else `%{since: ms}`, since when it is not, or nil when that is not known, as
  for a host whose processes don't run. It asks that host's `CodingAgentFramework.Link.Heard` alone.
  """
  @spec unheard(GenServer.server(), String.t()) :: nil | %{since: integer | nil}
  def unheard(links, host) do
    with {:ok, heard} <- Link.Hosts.part(links, host, :heard),
         {:ok, %{state: :heard}} <- Link.Heard.read(heard) do
      nil
    else
      {:ok, %{since: since}} -> %{since: since}
      _ -> %{since: nil}
    end
  end

  defp ended(links, host, named) do
    with {:ok, states} <- Link.Hosts.read(links) do
      case states do
        %{^host => {:ended, _last, at}} when named in [:now, at] -> {:ok, at}
        %{^host => state} -> {:refused, state}
        _ -> {:refused, :unknown_host}
      end
    end
  end
end
