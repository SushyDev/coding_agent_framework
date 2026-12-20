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

  Right after it starts it calls `Scheduler.reopen/1`: a drain that ran because a part before it
  restarted ends with that restart. The call runs in `handle_continue/2`, not in `init/1`
  (F-721): a `Scheduler` that is slow to answer, as at a start under load while its first check
  asks each lease's owner, never fails the tree's start. A new `Scheduler` does not drain, so at
  a tree's start nothing waits on the reopen. A `Scheduler` that kept running through this
  child's stop refuses each request with no lease yet `{:stopping, nil}` until it reads the
  reopen. A reopen that timed out stays in the `Scheduler`'s mailbox and runs when read; any
  answer other than `{:ok, :open}` is logged.

  Options: `scheduler:` (the `Scheduler`), `timeout:` (ms each call waits, 2,000 by default)
  and `notify:` (called with `{:reopen, outcome}`, the reopen's answer, once it is known; by
  default nothing). The supervisor's `shutdown` for it must be above `timeout:`.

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

    s = %{
      scheduler: Keyword.fetch!(opts, :scheduler),
      timeout: Keyword.get(opts, :timeout, @timeout),
      notify: Keyword.get(opts, :notify, fn _ -> :ok end)
    }

    {:ok, s, {:continue, :reopen}}
  end

  @impl true
  def handle_continue(:reopen, s) do
    outcome = Scheduler.reopen(s.scheduler, timeout: s.timeout)

    if outcome != {:ok, :open},
      do: Logger.warning("caf: the scheduler's reopen at a start: #{inspect(outcome)}")

    s.notify.({:reopen, outcome})
    {:noreply, s}
  end

  @impl true
  def terminate(_reason, %{scheduler: scheduler, timeout: timeout}) do
    case Scheduler.drain(scheduler, timeout: timeout) do
      {:ok, _refused} -> :ok
      other -> Logger.warning("caf: the scheduler's drain at a stop: #{inspect(other)}")
    end
  end
end
