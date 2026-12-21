defmodule CodingAgentFramework.Intake.Drain do
  @moduledoc """
  The child that drains an `Intake`'s holds before its hooks' listener stops (F-335,
  `model/tla/Hold.tla`'s `DrainStarts` and `Drains`). The embedding app starts it right after
  the listener, under a `:rest_for_one` supervisor, so a stop ends it first. It does nothing
  while it runs. Its `terminate/2` calls `Intake.drain/2`, so each held hook is answered with a
  pass and its row says `passed` before the listener goes; the listener then has no held
  request open, and stops at once whatever its own bound. It traps exits, so `terminate/2` runs
  when its supervisor stops it.

  Right after it starts it calls `Intake.reopen/1`: a drain that ran because the listener
  restarted ends with that restart. The call runs in `handle_continue/2`, not in `init/1`
  (F-721), so an `Intake` that is slow to answer under load never fails the tree's start. A
  reopen that timed out stays in the `Intake`'s mailbox and runs when read; any answer other
  than `{:ok, :open}` is logged.

  Options: `intake:` (the `Intake`), `timeout:` (ms the drain waits for the plug's writes, and
  ms the reopen's call waits, 2,000 by default) and `notify:` (called with `{:reopen, outcome}`,
  the reopen's answer, once it is known; by default nothing). The supervisor's `shutdown` for
  it must be above `timeout:`.

      children = [
        {CodingAgentFramework.Intake, db: "/srv/caf/intake.db", host: "laptop", name: MyApp.Intake},
        {Bandit, ip: {127, 0, 0, 1}, port: 4790,
         plug: {CodingAgentFramework.Intake.Plug, intake: MyApp.Intake, secret: secret}},
        Supervisor.child_spec({CodingAgentFramework.Intake.Drain, intake: MyApp.Intake},
          shutdown: 3_000)
      ]

      Supervisor.start_link(children, strategy: :rest_for_one)
  """

  use GenServer

  require Logger

  alias CodingAgentFramework.Intake

  @timeout 2_000

  @doc "Starts the drain's child. Options as in the module's doc."
  @spec start_link(keyword) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    s = %{
      intake: Keyword.fetch!(opts, :intake),
      timeout: Keyword.get(opts, :timeout, @timeout),
      notify: Keyword.get(opts, :notify, fn _ -> :ok end)
    }

    {:ok, s, {:continue, :reopen}}
  end

  @impl true
  def handle_continue(:reopen, s) do
    outcome = Intake.reopen(s.intake, timeout: s.timeout)

    if outcome != {:ok, :open},
      do: Logger.warning("caf: the intake's reopen at a start: #{inspect(outcome)}")

    s.notify.({:reopen, outcome})
    {:noreply, s}
  end

  @impl true
  def terminate(_reason, %{intake: intake, timeout: timeout}) do
    case Intake.drain(intake, timeout: timeout) do
      {:ok, _settled} -> :ok
      other -> Logger.warning("caf: the intake's drain at a stop: #{inspect(other)}")
    end
  end
end
