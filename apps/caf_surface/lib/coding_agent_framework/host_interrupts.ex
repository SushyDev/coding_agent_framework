defmodule CodingAgentFramework.HostInterrupts do
  @moduledoc """
  A call that interrupts an agent on another host (F-891): the function that `MCP` has as its `host_interrupts:`.
  `HostSeats.Interrupts` has the rules and the answers. It runs in the caller, but for the wait, which is a task of
  its own: a panel that calls has cues of its own in its mailbox.

  A link that is down, a node that does not know interrupts and an agent with no open turn are refused before
  anything is stored. Then the call has its row in `Acts`, and after that its order. It waits for the cue of the
  outcome until its bound is over, and is `late` then. Its row stays `acted`, and the next pass of
  `Delegates.HostReports` that finds the outcome settles it.

  `at` has the instance's `path:`, the store file, its `acts:` and `cues:`, `part:`, a function that gives a
  process of the host's link by its name, and `within:`, the bound in ms (`HostSeats.Interrupts.within/0`).
  """

  alias CodingAgentFramework.{Acts, Cues, HostReads, Link, Store}
  alias CodingAgentFramework.HostSeats.Interrupts

  @type at :: %{
          path: String.t(),
          acts: GenServer.server(),
          cues: GenServer.server(),
          part: (atom -> {:ok, pid} | {:refused, term} | {:unknown, term}),
          within: pos_integer
        }

  @doc "Interrupts the turn of `agent` on `host` for `caller`, whose right to do it was checked."
  @spec ask(at, String.t(), String.t(), String.t()) ::
          Interrupts.answer() | {:refused | :unknown, term}
  def ask(at, host, agent, caller) do
    ends = now() + at.within

    with {:ok, link, connection} <- connected(at.part, host),
         {:ok, {:ok, asked}} <- read(at.path, &Interrupts.named(&1, host, agent, at.within)),
         {:ok, act} <- Acts.claim(at.acts, caller, agent, nil, "interrupt", detail: asked),
         {:ok, :acted} <- Acts.acted(at.acts, act) do
      order = &Interrupts.order(&1, agent, asked, connection)
      look = fn -> read(at.path, &Interrupts.outcome(&1, agent, asked)) end
      answer = waited(at, host, fn -> sent(link, host, order) || wait(host, look, ends) end)
      if answer != late(host), do: Acts.answered(at.acts, act, answer)
      answer
    else
      # Of `named/4`.
      {:ok, refused} -> refused
      :busy -> Interrupts.refused(host, :not_sent)
      # A pass settled the row, since its bound is over.
      {:refused, {:not_open, _}} -> Interrupts.refused(host, :not_sent)
      other -> other
    end
  end

  @doc """
  What came of the last interrupt of `agent` on `host`, as `HostSeats.Interrupts.last/3` says. `{:refused, :busy}`
  when the store can't be read now.
  """
  @spec last(String.t(), String.t(), String.t()) :: nil | Interrupts.answer() | {:refused, :busy}
  def last(path, host, agent) do
    case read(path, &Interrupts.last(&1, host, agent)) do
      {:ok, answer} -> answer
      :busy -> {:refused, :busy}
    end
  end

  defp connected(part, host) do
    with {:ok, link} <- part.(:link),
         {:ok, %{name: name, knows: knows}} <- Link.connection(link) do
      if "interrupt" in knows,
        do: {:ok, link, name},
        else: Interrupts.refused(host, :other_release)
    else
      _ ->
        case HostReads.silent(host, part) do
          {:refused, {:host_off, ^host, since}} -> Interrupts.refused(host, {:host_off, since})
          {:refused, {why, ^host}} -> Interrupts.refused(host, why)
        end
    end
  end

  defp read(path, fun) do
    with {:refused, _} <- Store.snapshot(path, fn db, _tables -> fun.(db) end), do: :busy
  end

  defp waited(at, host, fun) do
    task =
      Task.async(fn ->
        # Without its cues the wait still looks once more at its end.
        _ = Cues.subscribe(at.cues, self(), ["host_agents:#{host}"])
        fun.()
      end)

    # The bound of the call to the link may come on top of the wait.
    case Task.yield(task, at.within + 10_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      _ -> late(host)
    end
  end

  # Nil once the order may be stored. A refusal of the link stores nothing.
  defp sent(link, host, order) do
    case Link.write(link, order) do
      {:refused, {:interrupt, _, _}} = no -> no
      {:refused, :removed} -> Interrupts.refused(host, :host_removed)
      {:refused, _} -> Interrupts.refused(host, :not_sent)
      _stored_or_unknown -> nil
    end
  end

  defp wait(host, look, ends) do
    left = ends - now()

    case look.() do
      {:ok, {_, _} = answer} -> answer
      _not_yet when left <= 0 -> late(host)
      _not_yet -> wait_on(host, look, ends, left)
    end
  end

  # With no cue it looks once more at the end of its bound.
  defp wait_on(host, look, ends, left) do
    receive do
      {:caf_cue, _} -> wait(host, look, ends)
    after
      left -> wait(host, look, ends)
    end
  end

  defp late(host), do: Interrupts.unknown(host, :late)
  defp now, do: System.monotonic_time(:millisecond)
end
