defmodule CodingAgentFramework.Runs.Weights do
  @moduledoc """
  Takes back the processor weight of a run that holds no lease any more (F-1004,
  `model/tla/RunWeight.tla`'s pass). One process with no name, started by the embedding app.

  `caf-run` gives a granted run a scope of its own, with a raised weight (`Runs.prepare/5`). The
  scope goes with its last process. Two cases leave it raised with no lease: a child outlives the
  run, or the lease is released while the run goes on. A pass sets such a scope back to 100,
  systemd's default:

  1. it lists the raised scopes of the holder's runs;
  2. then it reads the lease of each, so that a run granted in between is not in the list;
  3. it lowers each listed scope whose lease is released, or is not there.

  A pass runs at the start, at each cue `scheduler` and at each `:interval`. It keeps nothing, so a
  restart loses no scope. A lease that is not read leaves its own scope as it is, and the next pass reads
  it again.
  """
  use GenServer

  alias CodingAgentFramework.{Holder, Shell}

  require Logger

  @interval 30_000
  @timeout 5_000
  # systemd's own `CPUWeight=` of a unit that names none.
  @plain 100

  @doc """
  Starts the part. Options: `:holder`, the agents' `Holder`, on a host whose `scope` is
  `:systemd_user`; `:lease`, a function of a lease's id that answers as `Scheduler.lease/3`; and
  `:interval`, ms between two passes, #{@interval} by default.
  """
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "What it reads, for `Cues`: the topic `scheduler`."
  @spec reads() :: %{topics: [String.t()], cue: (GenServer.server(), map -> :ok)}
  def reads, do: %{topics: ["scheduler"], cue: &cue/2}

  @doc "Asks for a pass, without waiting for it. Cues that come during a pass ask for one more."
  @spec cue(GenServer.server(), map) :: :ok
  def cue(weights, _cue), do: GenServer.cast(weights, :cue)

  @doc """
  The raised scopes in what `systemctl show --property=Id,CPUWeight` prints, each with its lease.

      iex> CodingAgentFramework.Runs.Weights.raised(
      ...>   "Id=caf-1-a.run-7.scope\\nCPUWeight=200\\n\\nCPUWeight=100\\nId=caf-1-a.run-8.scope\\n")
      [{"caf-1-a.run-7.scope", 7}]
      iex> CodingAgentFramework.Runs.Weights.raised("Id=caf-1-a.run-9.scope\\nCPUWeight=[not set]\\n")
      []
  """
  @spec raised(String.t()) :: [{String.t(), non_neg_integer}]
  def raised(text) do
    for block <- String.split(text, "\n\n", trim: true),
        [_, unit, lease] <- [Regex.run(~r/^Id=(.+\.run-(\d+)\.scope)$/m, block)],
        [_, weight] <- [Regex.run(~r/^CPUWeight=(\d+)$/m, block)],
        String.to_integer(weight) > @plain,
        do: {unit, String.to_integer(lease)}
  end

  @impl true
  def init(opts) do
    s = %{
      holder: Keyword.fetch!(opts, :holder),
      lease: Keyword.fetch!(opts, :lease),
      interval: Keyword.get(opts, :interval, @interval),
      asked: false
    }

    {:ok, s, {:continue, :tick}}
  end

  @impl true
  def handle_continue(:tick, s), do: handle_info(:tick, s)

  @impl true
  def handle_cast(:cue, %{asked: true} = s), do: {:noreply, s}

  # Its own message goes behind the cues that came during a pass, so they make one more together.
  def handle_cast(:cue, s) do
    send(self(), :pass)
    {:noreply, %{s | asked: true}}
  end

  @impl true
  def handle_info(:tick, s) do
    pass(s)
    Process.send_after(self(), :tick, s.interval)
    {:noreply, s}
  end

  def handle_info(:pass, s) do
    pass(s)
    {:noreply, %{s | asked: false}}
  end

  defp pass(%{holder: h, lease: lease}) do
    show = ["show", "--property=Id,CPUWeight", "--", Holder.run_scopes(h)]

    case systemctl(h, show) do
      {:ok, %{status: 0, output: text}} ->
        for {unit, id} <- raised(text), do: settle(h, unit, lease.(id))

      why ->
        Logger.warning("runs: the raised weights are not read: #{inspect(why)}")
    end
  end

  defp settle(_h, _unit, {:ok, %{outcome: "granted", released_at: nil}}), do: :ok
  defp settle(h, unit, {:ok, _released}), do: lower(h, unit)
  defp settle(h, unit, {:refused, {:no_lease, _id}}), do: lower(h, unit)

  defp settle(_h, unit, why),
    do:
      Logger.warning("runs: the weight of #{unit} stays, its lease is not read: #{inspect(why)}")

  defp lower(h, unit) do
    case systemctl(h, ["set-property", "--runtime", "--", unit, "CPUWeight=#{@plain}"]) do
      {:ok, %{status: 0}} ->
        Logger.info("runs: #{unit} holds no lease any more, so its weight is #{@plain} again")

      other ->
        # A scope that ended since the list is done.
        unless match?({:ok, %{output: out}} when is_binary(out), other) and
                 String.contains?(elem(other, 1).output, "not found"),
               do: Logger.warning("runs: the weight of #{unit} stays: #{inspect(other)}")
    end
  end

  defp systemctl(h, args),
    do: Shell.run(h.host, h.systemctl, ["--user" | args], timeout: @timeout)
end
