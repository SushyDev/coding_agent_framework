defmodule CodingAgentFramework.MCP.Later do
  @moduledoc """
  A tool call that answers at once and delivers its outcome by message (F-709;
  `model/tla/Later.tla`; `docs/design.md`, "The agent's surface"). An agent's `end` of a
  delegate and `records` with a `then` step hold no turn for their act: the call answers once
  its work passes the point where it can no longer be refused early, and the outcome comes later
  as one message.

  `run/3` takes `work`, a function given `early`; `work` calls `early.(fields)` once at that
  point (an end once its claim is taken, `Acts.fix/6`'s `claimed:`), and answers the outcome.
  A worker, which nothing links to, runs `work`. Its watcher, also unlinked, decides what the
  caller gets:

  - `work` answers before it calls `early`: that answer is the call's, as before, and no
    message follows.
  - `work` calls `early`: the watcher calls `hooks.later` (the call's row written `later`) and
    only then hands the caller `{:early, fields}`. When the work answers, crashes or passes
    `bound`, the watcher calls `hooks.tell` with its outcome: the message, stored under the
    call's key, so a restart's sweep never makes it a second one.

  The worker and its watcher outlive the caller's process, so a turn that ends after the early
  answer loses no outcome. `bound` (ms) holds both: past it the worker is killed and the
  outcome is `{:unknown, {:timeout, bound}}`.

      Later.run(fn early -> early.(%{claim: 12}); {:ok, :stopped} end, 60_000, hooks)
      #=> {:early, %{claim: 12}}
      Later.run(fn _early -> {:refused, :live} end, 60_000, hooks)
      #=> {:refused, :live}
  """

  # How long the caller waits past `bound` for the watcher's word, which the watcher's own
  # bound makes come first.
  @slack 5_000

  @type outcome :: {:ok, term} | {:refused, term} | {:unknown, term}
  @type hooks :: %{later: (map -> term), tell: (outcome -> term)}

  # The fields of an ok start (`MCP`'s `started/1`). A later notice tells the rest of each.
  @start_said [:delegate, :already, :again, :queued, :barred, :waiting, :reason, :host, :waits]

  # What an ok end of a delegate on this host says it did that leaves its parent nothing to read.
  @ended [:stopped, :already_stopped, :ending, {:stopped, :unreported}]

  @doc """
  The `wake:` of the message that carries `outcome` of a `tool` call (`Mailbox.notify/4`): `:news`
  for an `end` or a `start_delegate` that went well and holds nothing its caller has not read, so
  it starts no turn by itself. Every other tool wakes, since the caller of `records` works on the
  lines. So does any shape not known here.

      iex> alias CodingAgentFramework.MCP.Later
      iex> ended = %{done: :stopped, claim: 4, settled: {:ok, :verified}}
      iex> Later.wake("end", {:ok, ended})
      :news
      iex> Later.wake("end", {:ok, %{ended | done: {:stopped, %{settled: [41]}}}})
      :news
      iex> Later.wake("end", {:ok, %{ended | done: {:stopped, :last_reply}}})
      true
      iex> Later.wake("start_delegate", {:ok, %{delegate: "app-fix", queued: true}})
      :news
      iex> Later.wake("start_delegate", {:refused, :no_seat})
      true
  """
  @spec wake(String.t(), term) :: true | :news
  def wake("end", {:ok, %{done: done, claim: _, settled: {:ok, :verified}} = said})
      when map_size(said) == 3,
      do: if(nothing_to_read?(done), do: :news, else: true)

  def wake("start_delegate", {:ok, %{delegate: _} = said}),
    do: if(Map.keys(said) -- @start_said == [], do: :news, else: true)

  def wake(_tool, _outcome), do: true

  # An end on another host answers a map (`HostSeats.Acts.stop/4`). `earlier` is why the end before
  # this one did not end the agent, which the parent may not have read.
  defp nothing_to_read?(%{end: how, earlier: nil, host: _} = done),
    do: map_size(done) == 3 and how in [:ordered, :on_its_way, :over]

  # The end settled messages of the caller's own (F-1102), which it wrote itself.
  defp nothing_to_read?({:stopped, %{settled: _} = at}),
    do: Map.delete(at, :settled) in [%{}, %{report: :unreported}]

  defp nothing_to_read?(done), do: done in @ended

  @doc "Runs `work` as the module's doc says; answers `{:early, fields}` or the work's outcome."
  @spec run(((map -> :ok) -> outcome), pos_integer, hooks) :: {:early, map} | outcome
  def run(work, bound, hooks) do
    caller = self()
    tag = make_ref()
    {pid, ref} = spawn_monitor(fn -> watch(caller, tag, work, bound, hooks) end)

    receive do
      {^tag, answer} ->
        Process.demonitor(ref, [:flush])
        answer

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:unknown, {:exit, Exception.format_exit(reason)}}
    after
      bound + @slack ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        receive(do: ({^tag, _late} -> :ok), after: (0 -> :ok))
        {:unknown, {:timeout, bound}}
    end
  end

  defp watch(caller, tag, work, bound, hooks) do
    me = self()
    {pid, ref} = spawn_monitor(fn -> send(me, {tag, :done, work.(&early(me, tag, &1))}) end)
    deadline = System.monotonic_time(:millisecond) + bound
    w = %{caller: caller, tag: tag, pid: pid, ref: ref, hooks: hooks, bound: bound, early: false}
    wait(w, deadline)
  end

  defp early(watcher, tag, fields) when is_map(fields) do
    send(watcher, {tag, :early, fields})
    :ok
  end

  defp wait(%{tag: tag, ref: ref, pid: pid, early: early} = w, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^tag, :early, fields} when not early ->
        w.hooks.later.(fields)
        send(w.caller, {tag, {:early, fields}})
        wait(%{w | early: true}, deadline)

      {^tag, :done, outcome} ->
        Process.demonitor(ref, [:flush])
        done(w, outcome)

      {:DOWN, ^ref, :process, ^pid, reason} ->
        done(w, {:unknown, {:crashed, Exception.format_exit(reason)}})
    after
      left ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        done(w, {:unknown, {:timeout, w.bound}})
    end
  end

  defp done(%{early: true, hooks: hooks}, outcome), do: hooks.tell.(outcome)
  defp done(%{caller: caller, tag: tag}, outcome), do: send(caller, {tag, outcome})

  @doc """
  The key the outcome of call `id` is stored under in `Mailbox` (`Mailbox.notify/4`): the
  worker's message and a restart's sweep share it, so only the first is stored. The id of a call from
  another host is the one that its node gave it (`MCP.call_once/6`).

      iex> CodingAgentFramework.MCP.Later.key(42)
      "mcp-call:42"
  """
  @spec key(integer | String.t()) :: String.t()
  def key(id), do: "mcp-call:#{id}"

  @doc """
  The message that carries call `id`'s outcome: the tool, the call's id, and the outcome as
  the tool would have answered it, in JSON.

      iex> CodingAgentFramework.MCP.Later.text(42, "end", ~s({"ok":"x"}))
      ~s(Outcome of your end call 42: {"ok":"x"})
  """
  @spec text(integer | String.t(), String.t(), String.t()) :: String.t()
  def text(id, tool, json), do: "Outcome of your #{tool} call #{id}: #{json}"
end
