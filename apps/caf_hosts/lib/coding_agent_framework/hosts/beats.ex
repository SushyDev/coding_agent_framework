defmodule CodingAgentFramework.Hosts.Beats do
  @moduledoc """
  `host_beats`: one row per pool host, its latest beat, which `CodingAgentFramework.Hosts`
  alone writes (`model/tla/Pool.tla`'s `hs`, `age`, `meas` and `veto`; F-368). A beat that
  could not be read writes nothing, so a row only grows old: by time alone its host goes late,
  then expires.

  The columns: `host` (the key), what the host has (`os`, `cores`, `memory` in bytes), what it
  measured (`load`, the 1-minute load; `free_cores`; `free_memory` in bytes; `pressure`, as
  JSON, Linux's `%{cpu: avg60, memory: avg60}` or macOS's `%{level: n}`), `veto` (every reason,
  as JSON; `[]` for none, see `CodingAgentFramework.Hosts.Measure`), `revision` (the host's
  flake revision, nil when it has none), and the times, wall-clock ms: `beat_at`, `late_at`
  (`beat_at` and the beat's interval and bound) and `expires_at` (`beat_at` and the expiry).

  A name that a later build wrote reads as unknown, and bars the host (F-982): an `os` as
  `{:unknown, text}`, with the reason `{:unknown, ["os", text]}` in the `veto`; a reason as
  `{:unknown, list}`, what was stored; a `pressure` key as its text. A new name is added to
  the lists here.

      iex> path = Path.join(CodingAgentFramework.TestHost.test_dir(), "beats.db")
      iex> alias CodingAgentFramework.Hosts.Beats
      iex> {:ok, db} = Beats.open(path)
      iex> m = %{os: :linux, cores: 4, memory: 8, load: 1.5, free_cores: 2, free_memory: 6,
      ...>   pressure: %{cpu: 1.0, memory: 0.0}, revision: "abc"}
      iex> :ok = Beats.put(db, "box", m, [{:cpu, 1.0, 0.5}], %{beat_at: 0, late_at: 10, expires_at: 20})
      iex> [row] = Beats.all(db)
      iex> {row.host, row.os, row.pressure, row.veto}
      {"box", :linux, %{cpu: 1.0, memory: 0.0}, [{:cpu, 1.0, 0.5}]}
      iex> for now <- [9, 10, 20], do: Beats.state(row, now)
      [:fresh, :late, :expired]
  """

  alias CodingAgentFramework.Store

  @columns ~w(host os cores memory load free_cores free_memory pressure veto revision beat_at
              late_at expires_at)a

  @schema """
  CREATE TABLE IF NOT EXISTS host_beats (
    host TEXT PRIMARY KEY, os TEXT NOT NULL, cores INTEGER NOT NULL, memory INTEGER NOT NULL,
    load REAL NOT NULL, free_cores INTEGER NOT NULL, free_memory INTEGER NOT NULL,
    pressure TEXT NOT NULL, veto TEXT NOT NULL, revision TEXT, beat_at INTEGER NOT NULL,
    late_at INTEGER NOT NULL, expires_at INTEGER NOT NULL);
  """

  @whys %{"revision" => :revision, "cpu" => :cpu, "memory" => :memory, "level" => :level}
  @unread %{"psi" => :psi, "level" => :level}
  @oses %{"linux" => :linux, "darwin" => :darwin}
  @pressures %{"cpu" => :cpu, "memory" => :memory, "level" => :level}

  @type db :: Store.db()

  @doc "Opens (and creates) the file at `path`, with the table."
  @spec open(String.t()) :: {:ok, db} | {:refused, term}
  def open(path), do: Store.open(path, @schema)

  @doc "Writes `host`'s latest beat in place of the one before."
  @spec put(db, String.t(), map, list, map) :: :ok
  def put(db, host, m, veto, times) do
    Store.upsert(db, "host_beats",
      host: host,
      os: Atom.to_string(m.os),
      cores: m.cores,
      memory: m.memory,
      load: m.load,
      free_cores: m.free_cores,
      free_memory: m.free_memory,
      pressure: Store.text(m.pressure),
      veto: Store.text(Enum.map(veto, &Tuple.to_list/1)),
      revision: m.revision,
      beat_at: times.beat_at,
      late_at: times.late_at,
      expires_at: times.expires_at
    )
  end

  @doc "Every host's row, by host."
  @spec all(db) :: [map]
  def all(db),
    do: db |> Store.select("host_beats", @columns, "1 = 1 ORDER BY host", []) |> Enum.map(&load/1)

  @doc """
  A row's state at `now` (wall-clock ms), as `Pool.tla` names a host's age: `:fresh` (`age` 0,
  a beat within its period), `:late` (`age` 1, a period passed without one) or `:expired` (the
  next passed too: the host is no longer live).
  """
  @spec state(map, integer) :: :fresh | :late | :expired
  def state(%{expires_at: e}, now) when now >= e, do: :expired
  def state(%{late_at: l}, now) when now >= l, do: :late
  def state(_row, _now), do: :fresh

  defp load(row) do
    {:ok, pressure} = JSON.decode(row.pressure)
    {:ok, veto} = JSON.decode(row.veto)
    os = name(@oses, row.os)
    barred = for {:unknown, text} <- [os], do: {:unknown, ["os", text]}

    %{
      row
      | os: os,
        pressure: Map.new(pressure, fn {k, v} -> {Map.get(@pressures, k, k), v} end),
        veto: barred ++ Enum.map(veto, &why/1)
    }
  end

  defp why(["unread", what]), do: {:unread, name(@unread, what)}

  defp why([why, read, bound]) when is_map_key(@whys, why),
    do: {Map.fetch!(@whys, why), read, bound}

  defp why(stored), do: {:unknown, stored}

  defp name(known, text), do: Map.get(known, text, {:unknown, text})
end
