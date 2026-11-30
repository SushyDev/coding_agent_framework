defmodule CodingAgentFramework.Scheduler.Drain do
  @moduledoc """
  The child that drains a `Scheduler`'s queue before it stops (F-340, `model/tla/Schedule.tla`'s
  `DrainStarts`). The embedding app starts it right after the `Scheduler`, under a
  `:rest_for_one` supervisor, so a stop ends it first. It does nothing while it runs. Its
  `terminate/2` calls `Scheduler.drain/2`, so each queued request is refused `stopping` and its
  requester told: a heavy command's wrapper queued on the hooks' listener (`Runs.Plug`) reads
  `retry stopping …` (F-412: it asks again after the stop) and ends its response, so that
  listener, which stops after the
  `Scheduler`, has no queued wrapper open and need not wait its bound for one. A lease granted
  before is untouched. It traps exits, so `terminate/2` runs when its supervisor stops it.

  When it starts it calls `Scheduler.reopen/1`: a drain that ran because a part before it
  restarted ends with that restart.

  Options: `scheduler:` (the `Scheduler`) and `timeout:` (ms the drain's call waits, 2,000 by
  default). The supervisor's `shutdown` for it must be above `timeout:`.

      children = [
        {CodingAgentFramework.Scheduler, db: "/srv/caf/caf.db", host: "laptop",
         resources: %{"slot" => 1}},
        Supervisor.child_spec({CodingAgentFramework.Scheduler.Drain, scheduler: scheduler},
          shutdown: 8_000)
      ]

  (In a tree the `Scheduler`'s pid is read when this child's spec is built, as the framework's
  own tree does.)
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Scheduler

  @timeout 2_000

  @doc "Starts the drain's child. Options as in the module's doc."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    scheduler = Keyword.fetch!(opts, :scheduler)
    timeout = Keyword.get(opts, :timeout, @timeout)

    case Scheduler.reopen(scheduler, timeout: timeout) do
      {:ok, :open} -> {:ok, %{scheduler: scheduler, timeout: timeout}}
      other -> {:stop, {:reopen, other}}
    end
  end

  @impl true
  def terminate(_reason, %{scheduler: scheduler, timeout: timeout}) do
    case Scheduler.drain(scheduler, timeout: timeout) do
      {:ok, _refused} -> :ok
      other -> Logger.warning("caf: the scheduler's drain at a stop: #{inspect(other)}")
    end
  end
end
