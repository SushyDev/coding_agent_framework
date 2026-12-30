defmodule CodingAgentFramework.Runs.NodePlug do
  @moduledoc """
  `POST /runs` on a node (F-891, unit 10): the wrapper of an agent's heavy command asks for a lease of the
  instance, for this host. It takes the asks of `CodingAgentFramework.Runs.Plug` and answers with its lines,
  so the wrapper is the same script. `CodingAgentFramework.Runs.NodeAsker` has the rows.

  The response is held open while the run waits: a line `queued …` for each place that is told, and an empty
  line each `beat:` ms. The wait counts from the wrapper's first ask, and at its end the answer is
  `refused caller_gone`, also with the link down. When the `NodeAsker` is gone, as in a restart of the node,
  the answer is `retry node_restart …`, and the wrapper asks again under its id.

  **The name is proven** (`model/tla/RunOwner.tla`). The agent on the wrapper's line was typed. `owner:` reads whose the
  wrapper's process is, before anything is stored, and an ask in the name of another agent is refused `not_your_name`. One in
  no agent's scope is refused `no_owner`, and one that can't be read `owner_unread`. Each says what to do. On a host with no scopes
  `owner:` is nil: nobody is refused, and the instance is told that the name is typed.

  **The snapshot.** Before the instance is told of a run, this makes the snapshot of the agent's worktree
  (`Runs.RunTree`), so that the run can go to another host. With none, as when git fails or the wrapper is in another
  folder, the run stays on this host, and the wrapper prints `here only (…)`, which says why.

  **A run on another host** (`model/tla/HostLog.tla`): once its order names a job, the connection says `started …`,
  and `followed`, which has the wrapper ask again when it is cut. Then come the job's log from its file here
  (`Runs.RunLog`), as lines of `Runs.LogLines`, and the end. An ask with `follow` has the `job` it printed and
  `got`, how many lines. Without them, as from the script of an older release, it starts at the first line.

  The end comes after the last byte. When the log is not whole here, a `note …` says so just before it. While
  the link is down, one says so each `note_every:` ms.

  What this host can't do yet is refused with its name, `refused not_on_this_host - <what>`: `--host`,
  `--pool`, `--beside`, a class other than `heavy`, and the ask `cancel` of a run elsewhere. Only the agent's own
  worktree goes to another host, so a sibling checkout would be missing there.

  **`--timeout` and `--data`** go to the instance with the run, under the bounds of `Runs.Plug`. Each order names those
  that the instance took. When one is missing, as from an instance of an older release, the wrapper is refused
  `not_kept - <options>: <why>`, whatever the order says (rule 8 of `model/tla/HostRun.tla`). The wrapper ends, and so
  its run is over, with a job that began.

  Options: `runs:`, a function that answers the `NodeAsker`'s pid or nil; `owner:`, as `Runs.Plug` takes it, or nil; `secret:`, as `Runs.Plug` takes it;
  and `beat:`, `wait:`, `max_wait:` and `max_timeout:`, with its defaults; `tail:`, how often a log's file is read, 1,000 ms;
  and `note_every:`, 5 minutes.

      iex> plug = CodingAgentFramework.Runs.NodePlug
      iex> opts = plug.init(runs: fn -> nil end, owner: nil, secret: "s")
      iex> conn = Plug.Test.conn(:post, "/runs", "host=box&class=heavy")
      iex> conn = conn |> Plug.Conn.put_req_header("x-caf-secret", "s") |> plug.call(opts)
      iex> conn.resp_body
      "refused not_on_this_host - --host\\n"
  """

  @behaviour Plug

  alias CodingAgentFramework.{Copies, PhysicalPath, Runs}
  alias CodingAgentFramework.Runs.{HostRuns, LogLines, NodeAsker, RunLog, RunTree}

  # How long past the run's wait the instance's own refusal is waited for, which says more.
  @slack 2_000
  # A snapshot of this repository took under a second. One that is late is not waited for.
  @snapshot 30_000
  # The most of a log that is read at once.
  @piece 65_536

  @impl true
  def init(opts) do
    %{
      runs: Keyword.fetch!(opts, :runs),
      # Never left out unsaid: a host with scopes would then take any name.
      owner: Keyword.fetch!(opts, :owner),
      secret: Runs.Plug.checker(Keyword.fetch!(opts, :secret)),
      beat: Keyword.get(opts, :beat, Runs.Plug.beat()),
      wait: Keyword.get(opts, :wait, Runs.wait()),
      max_wait: Keyword.get(opts, :max_wait, Runs.max_wait()),
      max_timeout: Keyword.get(opts, :max_timeout, Runs.max_timeout()),
      tail: Keyword.get(opts, :tail, 1_000),
      note_every: Keyword.get(opts, :note_every, 300_000)
    }
  end

  @impl true
  def call(conn, opts) do
    with {:ok, fields, conn} <- Runs.Plug.fields(conn, opts.secret) do
      case elsewhere(fields) || Runs.ask(fields) do
        {:ok, ask} when is_map_key(fields, "follow") -> follow(conn, opts, ask, fields)
        {:ok, %{command: nil}} -> Runs.Plug.answer(conn, "refused bad_cmd -")
        {:ok, ask} -> options(conn, opts, Map.put(ask, :cwd, fields["cwd"]), fields)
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
      given.("host") -> "--host"
      given.("pool") -> "--pool"
      given.("beside") -> "--beside"
      fields["class"] in ~w(delegate landing light) -> "class #{fields["class"]}"
      true -> nil
    end
  end

  # Before anything runs, as on the instance's own host.
  defp options(conn, opts, ask, fields) do
    case {Runs.fetch_paths(fields["fetch"]), Runs.data(fields["data"])} do
      {:bad, _} -> Runs.Plug.answer(conn, "refused bad_fetch -")
      {_, :bad} -> Runs.Plug.answer(conn, "refused bad_data -")
      {paths, data} -> lease(conn, opts, %{ask | fetch: paths, data: data})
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

      ask.timeout != nil and ask.timeout > opts.max_timeout ->
        Runs.Plug.answer(conn, "refused bad_timeout -")

      left <= 0 ->
        Runs.Plug.answer(conn, Runs.Plug.refused(:caller_gone, now))

      true ->
        w = %{id: ask.id, first: first, total: total, until: mono() + left}
        asked(conn, opts, ask, Map.put(w, :options, HostRuns.keeps(ask)), left)
    end
  end

  defp asked(conn, opts, ask, w, left) do
    [pid, start] = String.split(ask.holder, " ", parts: 2)
    run = %{run: ask.id, agent: ask.agent, pid: pid, start: start, class: "heavy"}

    run =
      Map.merge(run, %{command: ask.command, place: ask.place_key, wait: left, fetch: ask.fetch})

    run = Map.merge(run, Map.take(ask, [:timeout, :data]))

    with asker when is_pid(asker) <- opts.runs.(),
         {:ok, owner} <- owner(opts.owner, ask),
         w = Map.put(w, :ref, Process.monitor(asker)),
         {:ok, conn, said} <- known(conn, w, asker, Map.put(run, :owner, owner), ask.cwd) do
      # An ask again was told its place before.
      if said.job == nil and not NodeAsker.answer?(said) and ask.again and unkept(w, said) == [],
        do: wait(Runs.Plug.chunked(conn), opts, w),
        else: told(conn, opts, w, said)
    else
      gone when gone in [nil, {:unknown, :no_asker}] ->
        Runs.Plug.answer(conn, Runs.Plug.retry(:node_restart, w))

      {:not_run, why} ->
        Runs.Plug.answer(conn, "refused #{why}")

      {:refused, why} ->
        Runs.Plug.answer(conn, "refused #{Runs.Plug.word(why)} -")

      {:unknown, why} ->
        Runs.Plug.answer(conn, "unknown #{Runs.Plug.word(why)}")
    end
  end

  # RunOwner.tla's `Tell`.
  defp owner(nil, _ask), do: {:ok, "typed"}

  defp owner(find, %{agent: agent, holder: process}) do
    case find.(process) do
      {:ok, ^agent} ->
        {:ok, "proven"}

      {:ok, you} ->
        {:not_run,
         "not_your_name - the wrapper's line names #{agent}, and you are #{you}; " <>
           "call the command again without the wrapper in front"}

      {:refused, _no_scope} ->
        {:not_run,
         "no_owner - the wrapper runs in no agent's scope; run the command from your own Bash call"}

      {:unknown, _why} ->
        {:not_run, "owner_unread - whose process the wrapper is could not be read; try again"}
    end
  end

  defp known(conn, w, asker, run, cwd) do
    with {:snapshot, trees, worktree} <- NodeAsker.ask(asker, run),
         :ok <- inside(worktree, run, cwd) do
      {commit, why} = snapshot(trees, worktree, run, cwd)
      run = %{run | wait: max(w.until - mono(), 1)}

      with {:ok, said} <- NodeAsker.ready(asker, run, commit),
           {:ok, conn} <- alone(conn, why),
           do: {:ok, conn, said}
    else
      {:ok, said} -> {:ok, conn, said}
      no -> no
    end
  end

  # The instance knows nothing of the run yet. A run in another folder stays on this host, and fetches nothing.
  defp inside(worktree, run, cwd) do
    if same?(worktree, cwd) and Copies.outside(worktree, run.fetch) != [],
      do: {:refused, :bad_fetch},
      else: :ok
  end

  defp snapshot(trees, worktree, run, cwd) do
    bound = [timeout: min(run.wait, @snapshot), fetch: run.fetch]

    with {:folder, true} <- {:folder, same?(worktree, cwd)},
         {:ok, commit} <- RunTree.snap(trees, run.run, worktree, bound) do
      {commit, nil}
    else
      {:folder, false} -> {nil, "its folder is not the agent's worktree"}
      {_, {:git, step, _}} -> {nil, "no copy of the worktree: git #{step} failed"}
      {_, why} -> {nil, "no copy of the worktree: #{Runs.Plug.word(why)}"}
    end
  end

  defp same?(worktree, cwd) do
    is_binary(worktree) and is_binary(cwd) and
      match?(
        {{:ok, real}, {:ok, real}},
        {PhysicalPath.resolve(worktree), PhysicalPath.resolve(cwd)}
      )
  end

  # A `note`, which the wrapper prints and waits on. A line that began with `here` would be an answer to it: it
  # would run its command with no lease. A write that fails is seen again at the next one.
  defp alone(conn, nil), do: {:ok, conn}

  defp alone(conn, why) do
    conn = Runs.Plug.chunked(conn)

    case Plug.Conn.chunk(conn, "note here only (#{why})\n") do
      {:ok, conn} -> {:ok, conn}
      {:error, _} -> {:ok, conn}
    end
  end

  # A wrapper whose connection was cut. A run always has one such cut when it outlives its wait: the bound of the
  # wrapper's first `curl` is that wait, and only the asks after it have the job's timeout too. One that
  # gets no answer here asks again.
  defp follow(conn, opts, ask, fields) do
    got =
      case Integer.parse(fields["got"] || "") do
        {n, ""} when n >= 0 -> n
        _none -> 0
      end

    with asker when is_pid(asker) <- opts.runs.(),
         w = %{id: ask.id, ref: Process.monitor(asker)},
         {:ok, %{job: job} = said} when job != nil <- NodeAsker.follow(asker, ask.id, ask.holder) do
      if fields["job"] == job,
        do: conn |> Runs.Plug.chunked() |> read(opts, streamed(w, said, got)),
        else: told(conn, opts, w, said)
    else
      nil -> Runs.Plug.answer(conn, "unknown no_asker")
      {:ok, _no_job} -> Runs.Plug.answer(conn, "unknown no_job")
      {:refused, why} -> Runs.Plug.answer(conn, "refused #{Runs.Plug.word(why)} -")
      {:unknown, why} -> Runs.Plug.answer(conn, "unknown #{Runs.Plug.word(why)}")
    end
  end

  # What the `NodeAsker` said of a run whose job this connection does not stream.
  defp told(conn, opts, w, said) do
    unkept = unkept(w, said)

    cond do
      unkept != [] ->
        done(
          conn,
          w,
          "refused not_kept - #{Enum.map_join(unkept, " ", &("--" <> &1))}: an instance of an older release " <>
            "took the run without it; a job that began is ended"
        )

      said.job != nil ->
        started = "started on #{said.host} (job #{said.job})\nfollowed\n"
        w = streamed(w, said, 0)
        send_on(Runs.Plug.chunked(conn), w, started, &read(&1, opts, w))

      NodeAsker.answer?(said) ->
        done(conn, w, said.line)

      said.line == nil ->
        wait(Runs.Plug.chunked(conn), opts, w)

      true ->
        say(Runs.Plug.chunked(conn), opts, w, said.line)
    end
  end

  # The options that the instance's last order does not name. A refusal is told as it is, as nothing ran. An ask that
  # follows a job names none: its wrapper was told of a job only once they were kept.
  defp unkept(%{options: options}, %{keeps: keeps, line: line}) when is_binary(keeps) do
    if String.starts_with?(line || "", "refused"), do: [], else: options -- String.split(keeps)
  end

  defp unkept(_w, _said), do: []

  defp wait(conn, opts, %{id: id, ref: ref} = w) do
    left = w.until + @slack - mono()

    receive do
      {:node_run, ^id, said} ->
        told(conn, opts, w, said)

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
  defp say(conn, opts, w, line), do: send_on(conn, w, line <> "\n", &wait(&1, opts, w))

  defp send_on(conn, w, text, next) do
    case Plug.Conn.chunk(conn, text) do
      {:ok, conn} -> next.(conn)
      {:error, _} -> done(conn, w)
    end
  end

  # `at`: the offset of the next byte. `beat` and `note`: when the last ones were due.
  defp streamed(w, said, got) do
    log = %{said: said, at: 0, lines: LogLines.new(got), beat: mono(), note: now()}
    Map.merge(w, log)
  end

  # The end is told only once a read finds no more, so no byte comes after it.
  defp read(conn, opts, %{said: said} = w) do
    case RunLog.read(said.logs, w.id, said.job, w.at, @piece) do
      {:ok, %{text: text}} when text != "" ->
        {lines, state} = LogLines.feed(w.lines, text)
        w = %{w | at: w.at + byte_size(text), lines: state}

        if lines == [],
          do: read(conn, opts, w),
          else: send_on(conn, w, Enum.map(lines, &[&1, "\n"]), &read(&1, opts, w))

      _no_more when said.size != nil ->
        last = LogLines.last(w.lines) ++ gaps(said, w.at)
        send_on(conn, w, Enum.map(["" | last], &[&1, "\n"]), &done(&1, w, said.line))

      _no_more ->
        tail(conn, opts, w)
    end
  end

  defp tail(conn, opts, %{id: id, ref: ref, said: %{job: job}} = w) do
    receive do
      {:node_run, ^id, %{job: ^job} = said} ->
        read(conn, opts, %{w | said: said})

      # Another job, as when the first one was lost, or the run is over.
      {:node_run, ^id, said} ->
        told(conn, opts, w, said)

      # With no end, the wrapper asks again.
      {:DOWN, ^ref, :process, _, _} ->
        done(conn, w)
    after
      opts.tail -> beat(conn, opts, w)
    end
  end

  # A line now and then, so that a wrapper which is gone is seen. A link that is down is told at each
  # `note_every` ms since it went.
  defp beat(conn, opts, w) do
    [since, now] = [w.said.since, now()]
    told = &div(&1 - since, opts.note_every)

    cond do
      since != nil and told.(now) > max(told.(w.note), 0) ->
        text =
          "note no link since #{Runs.Plug.time(since)}; the run on #{w.said.host} goes on, " <>
            "and its log comes when the link is back\n"

        w = %{w | note: now, beat: mono()}
        send_on(conn, w, text, &read(&1, opts, w))

      mono() - w.beat >= opts.beat ->
        w = %{w | beat: mono()}
        send_on(conn, w, "\n", &read(&1, opts, w))

      true ->
        read(conn, opts, w)
    end
  end

  # Why the log is not whole here.
  defp gaps(said, at) do
    own = if String.starts_with?(said.line, "ended exit "), do: "; the exit code is the job's own"
    lost = said.size - at

    gap =
      case said.gap do
        "unread" ->
          "the rest of the log could not be read, after #{said.size} bytes#{own}"

        "cut" ->
          "the log is cut here after #{said.size} bytes; the whole log is on #{said.host} (job #{said.job})"

        _whole ->
          nil
      end

    short = if lost > 0, do: "#{lost} bytes at the end of the log are missing here#{own}"
    for text <- [short, gap], text != nil, do: "note " <> text
  end

  defp done(conn, w, line), do: conn |> done(w) |> Runs.Plug.answer(line)

  defp done(conn, w) do
    Process.demonitor(w.ref, [:flush])
    conn
  end

  defp now, do: System.system_time(:millisecond)
  defp mono, do: System.monotonic_time(:millisecond)
end
