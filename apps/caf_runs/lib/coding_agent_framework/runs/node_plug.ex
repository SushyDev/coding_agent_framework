defmodule CodingAgentFramework.Runs.NodePlug do
  @moduledoc """
  `POST /runs` on a node (F-891, unit 10): the wrapper of an agent's heavy command asks for a lease of the
  instance, for this host. It takes the asks of `CodingAgentFramework.Runs.Plug` and answers with its lines,
  so the wrapper is the same script. `CodingAgentFramework.Runs.NodeAsker` has the rows.

  The response is held open while the run waits: a line `queued …` for each place that is told, and an empty
  line each `beat:` ms. The wait counts from the wrapper's first ask, and at its end the answer is
  `refused caller_gone`, also with the link down. When the `NodeAsker` is gone, as in a restart of the node,
  the answer is `retry node_restart …`, and the wrapper asks again under its id.

  What this host can't do yet is refused with its name, `refused not_on_this_host - <what>`: `--host`,
  `--pool`, a class other than `heavy`, and the asks `cancel` and `follow` of a run elsewhere.

  Options: `runs:`, a function that answers the `NodeAsker`'s pid or nil; `secret:`, as `Runs.Plug` takes it;
  and `beat:`, `wait:` and `max_wait:`, with its defaults.

      iex> plug = CodingAgentFramework.Runs.NodePlug
      iex> opts = plug.init(runs: fn -> nil end, secret: "s")
      iex> conn = Plug.Test.conn(:post, "/runs", "host=box&class=heavy")
      iex> conn = conn |> Plug.Conn.put_req_header("x-caf-secret", "s") |> plug.call(opts)
      iex> conn.resp_body
      "refused not_on_this_host - --host\\n"
  """

  @behaviour Plug

  alias CodingAgentFramework.Runs
  alias CodingAgentFramework.Runs.NodeAsker

  # How long past the run's wait the instance's own refusal is waited for, which says more.
  @slack 2_000

  @impl true
  def init(opts) do
    %{
      runs: Keyword.fetch!(opts, :runs),
      secret: Runs.Plug.checker(Keyword.fetch!(opts, :secret)),
      beat: Keyword.get(opts, :beat, Runs.Plug.beat()),
      wait: Keyword.get(opts, :wait, Runs.wait()),
      max_wait: Keyword.get(opts, :max_wait, Runs.max_wait())
    }
  end

  @impl true
  def call(conn, opts) do
    with {:ok, fields, conn} <- Runs.Plug.fields(conn, opts.secret) do
      case elsewhere(fields) || Runs.ask(fields) do
        {:ok, %{command: nil}} -> Runs.Plug.answer(conn, "refused bad_cmd -")
        {:ok, ask} -> lease(conn, opts, ask)
        {:refused, {:bad, field}} -> Runs.Plug.answer(conn, "refused bad_#{field} -")
        what -> Runs.Plug.answer(conn, "refused not_on_this_host - #{what}")
      end
    end
  end

  # Runs elsewhere are a later unit. nil for a run of this host.
  defp elsewhere(fields) do
    given = &(fields[&1] not in [nil, ""])

    cond do
      given.("cancel") -> "cancel"
      given.("follow") -> "follow"
      given.("host") -> "--host"
      given.("pool") -> "--pool"
      fields["class"] in ~w(delegate landing light) -> "class #{fields["class"]}"
      true -> nil
    end
  end

  defp lease(conn, opts, ask) do
    now = System.os_time(:millisecond)
    total = ask.wait || opts.wait
    first = min(ask.first || now, now)
    left = first + total - now

    cond do
      total > opts.max_wait ->
        Runs.Plug.answer(conn, "refused long_wait -")

      left <= 0 ->
        Runs.Plug.answer(conn, Runs.Plug.refused(:caller_gone, now))

      true ->
        asked(
          conn,
          opts,
          ask,
          %{id: ask.id, first: first, total: total, until: mono() + left},
          left
        )
    end
  end

  defp asked(conn, opts, ask, w, left) do
    [pid, start] = String.split(ask.holder, " ", parts: 2)
    run = %{run: ask.id, agent: ask.agent, pid: pid, start: start, class: "heavy"}
    run = Map.merge(run, %{command: ask.command, place: ask.place_key, wait: left})

    with asker when is_pid(asker) <- opts.runs.(),
         w = Map.put(w, :ref, Process.monitor(asker)),
         {:ok, line} <- NodeAsker.ask(asker, run) do
      cond do
        NodeAsker.answer?(line) -> done(conn, w, line)
        # An ask again was told its place before.
        line == nil or ask.again -> wait(Runs.Plug.chunked(conn), opts, w)
        true -> say(Runs.Plug.chunked(conn), opts, w, line)
      end
    else
      gone when gone in [nil, {:unknown, :no_asker}] ->
        Runs.Plug.answer(conn, Runs.Plug.retry(:node_restart, w))

      {:refused, why} ->
        Runs.Plug.answer(conn, "refused #{Runs.Plug.word(why)} -")

      {:unknown, why} ->
        Runs.Plug.answer(conn, "unknown #{Runs.Plug.word(why)}")
    end
  end

  defp wait(conn, opts, %{id: id, ref: ref} = w) do
    left = w.until + @slack - mono()

    receive do
      {:node_run, ^id, line} ->
        if NodeAsker.answer?(line), do: done(conn, w, line), else: say(conn, opts, w, line)

      {:DOWN, ^ref, :process, _, _} ->
        Runs.Plug.answer(conn, Runs.Plug.retry(:node_restart, w))
    after
      max(min(opts.beat, left), 0) ->
        if left <= 0,
          do: done(conn, w, Runs.Plug.refused(:caller_gone, System.os_time(:millisecond))),
          else: say(conn, opts, w, "")
    end
  end

  # A write that fails ends this process, and the run's row stays: its process may ask again.
  defp say(conn, opts, w, line) do
    case Plug.Conn.chunk(conn, line <> "\n") do
      {:ok, conn} -> wait(conn, opts, w)
      {:error, _} -> done(conn, w)
    end
  end

  defp done(conn, w, line), do: conn |> done(w) |> Runs.Plug.answer(line)

  defp done(conn, w) do
    Process.demonitor(w.ref, [:flush])
    conn
  end

  defp mono, do: System.monotonic_time(:millisecond)
end
