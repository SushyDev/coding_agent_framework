defmodule CodingAgentFramework.HostAgentsSource do
  @moduledoc """
  The agents of one host as a source of the `Tracker` (F-891, unit 11): `HostSeats.Shown` read from the
  instance's own store, so no host is asked. Its ids are the agents' names, as in the cue
  `host_agents:<host>` that each writer of those tables sends after its commit.

      {HostAgentsSource, db: path, host: "mac"}
  """

  @behaviour CodingAgentFramework.Tracker.Source

  alias CodingAgentFramework.HostSeats

  @impl true
  def open(opts) do
    with {:ok, db} <- HostSeats.open(Keyword.fetch!(opts, :db)),
         do: {:ok, {db, Keyword.fetch!(opts, :host)}}
  end

  @impl true
  def describe(opts) do
    host = Keyword.fetch!(opts, :host)
    %{topic: "host_agents:#{host}", scope: {host, "host_agents"}, kind: :host_agents}
  end

  @impl true
  def read({db, host}, ids) do
    # The links write the rows as they come, so what is stored now is all there is.
    {:ok, %{read_at: System.os_time(:millisecond), rows: HostSeats.Shown.read(db, host, ids)}}
  end
end
