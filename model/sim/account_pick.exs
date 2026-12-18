# Replays a week of recorded usage under each candidate account-pick rule, with and without a
# compaction before each move (F-684), and prints per rule: moves per week, usage that expired
# unused, the cost of the moves, and the agent-hours held at a limit.
#
#     mix run --no-start model/sim/account_pick.exs <path to a copy of caf.db> [scale]
#
# `scale` (default 1.0) multiplies the replayed demand, not the calibration: 1.25 asks what the
# rules do when the fleet wants a quarter more than the allowances hold.
#
# It opens the database read-only and never writes it. It prints accounts only as A, B, C (in
# the order of their weekly resets) and never an agent's name, so its output can go into a build
# note of this public repository. docs/build-notes/F-684.md states what it assumes and why:
#
#   - Demand is `turn_costs`, one row per assistant message, kept once per (session, message),
#     since a copy of a transcript under another account repeats its rows. The replayed week is
#     the last seven whole hours' days; `turn_costs` is complete only from its first write.
#   - A message's weight against the weekly allowance is input + 1.25 cache writes + 0.1 cache
#     reads + 5 output, the ratios of the API's prices. The allowance is calibrated in the same
#     units, so only the ratios matter.
#   - Each account's allowance is the median of its fully recorded weekly windows: the weight
#     up to its limit (`symptoms` of kind `limited`, window `seven_day`), or the weight so far
#     over the share `usage_readings` reports. Each resets weekly at the time that table holds.
#     The five-hour window is left out.
#   - A move re-reads the conversation uncached on the new account: 130k tokens for a main, a
#     delegate's context at the move for a delegate. With compaction the agent first compacts
#     on the old account (its context read from a warm cache, and a summary written), and the
#     new account reads the compacted conversation: the median context right after the
#     compactions `turn_costs` shows, per kind. Compaction runs only from a reserve each account
#     keeps for it; with the reserve spent, the agent moves without compacting.
#   - Work an agent cannot run waits and runs later, no faster than the agent's own busiest
#     hour of the week. Demand while every account was limited is only what was recorded.
#   - The week is replayed @weeks times; the first @warmup are a warm-up (every account starts
#     empty) and the rest are averaged. A main keeps its account from week to week; a
#     delegate's week is its own.

defmodule AccountPickSim do
  @hour 3_600
  @week 7 * 86_400
  @weeks 6
  @warmup 2
  @main_move 130_000
  # Tokens a compaction writes as its summary (an assumption: its own call is not in turn_costs).
  @summary 10_000
  # Each account's share kept for compaction turns when they are on.
  @reserve 0.002
  @hysteresis 0.10
  @rules [:most_room, :soonest, :soonest_room, :home, :start_soonest]

  def main([path]), do: main([path, "1.0"])

  def main([path, scale]) do
    {scale, ""} = Float.parse(scale)
    {:ok, db} = Exqlite.Sqlite3.open(path, mode: :readonly)

    try do
      data = Map.put(load(db), :scale, scale)
      agents = demand(data)

      results =
        for rule <- @rules,
            compact <- [:none, :own, :haiku],
            do: {rule, compact, simulate(data, agents, rule, compact)}

      report(data, results)
    after
      Exqlite.Sqlite3.close(db)
    end
  end

  def main(_),
    do: IO.puts("usage: mix run --no-start model/sim/account_pick.exs <caf.db copy> [scale]")

  defp query(db, sql) do
    {:ok, stmt} = Exqlite.Sqlite3.prepare(db, sql)
    {:ok, rows} = Exqlite.Sqlite3.fetch_all(db, stmt)
    :ok = Exqlite.Sqlite3.release(db, stmt)
    rows
  end

  defp weight(input, out, read, write), do: input + 1.25 * write + 0.1 * read + 5 * out

  defp median([]), do: nil
  defp median(xs), do: xs |> Enum.sort() |> Enum.at(div(length(xs), 2))

  defp load(db) do
    [[began]] = query(db, "SELECT min(written_at) / 1000 FROM turn_costs")

    messages =
      query(db, """
      SELECT account, at / 1000, coalesce(agent, 'session:' || session_id),
             input, output, cache_read, cache_write
      FROM (SELECT *, row_number() OVER (PARTITION BY session_id, message_id
                                         ORDER BY written_at) AS n FROM turn_costs)
      WHERE n = 1 AND at IS NOT NULL ORDER BY at
      """)

    kinds =
      Map.new(query(db, "SELECT name, kind, parent FROM agents"), fn [n, k, p] -> {n, {k, p}} end)

    readings =
      for [a, used, resets, seen] <-
            query(db, "SELECT account, used, resets_at, seen_at / 1000 FROM usage_readings"),
          is_integer(resets),
          into: %{},
          do: {a, %{used: used, phase: rem(resets, @week), resets: resets, seen: seen}}

    order = readings |> Enum.sort_by(fn {_, r} -> r.phase end) |> Enum.map(&elem(&1, 0))

    limits =
      query(db, """
      SELECT evidence ->> 'account', evidence ->> 'until', min(since) / 1000 FROM symptoms
      WHERE kind = 'limited' AND evidence ->> 'window' = 'seven_day' GROUP BY 1, 2
      """)

    stop = messages |> List.last() |> Enum.at(1) |> div(@hour) |> Kernel.*(@hour)

    %{
      messages: messages,
      kinds: kinds,
      readings: readings,
      order: order,
      labels: order |> Enum.with_index() |> Map.new(fn {a, i} -> {a, <<?A + i>>} end),
      began: began,
      start: stop - @week,
      stop: stop,
      allowance: allowance(messages, limits, readings, order, began),
      compacted: compacted(db),
      live_moves:
        hd(
          hd(
            query(
              db,
              "SELECT count(*) FROM acts WHERE act = 'move' AND claimed_at / 1000 >= #{stop - @week} AND claimed_at / 1000 < #{stop}"
            )
          )
        )
    }
  end

  # The weight an account spent from `from` to `to`.
  defp spent(messages, account, from, to) do
    for [^account, at, _, i, o, r, w] <- messages, at >= from and at < to, reduce: 0.0 do
      sum -> sum + weight(i, o, r, w)
    end
  end

  # Each account's allowance and the points it came from.
  defp allowance(messages, limits, readings, order, began) do
    points =
      for(
        [a, until, at] <- limits,
        until - @week >= began,
        do: {a, :limit, spent(messages, a, until - @week, at)}
      ) ++
        for {a, r} <- readings,
            r.used >= 50 and r.resets - @week >= began,
            do: {a, :reading, spent(messages, a, r.resets - @week, r.seen) / (r.used / 100)}

    all = median(Enum.map(points, &elem(&1, 2)))

    caps =
      Map.new(order, fn a ->
        {a, median(for {^a, _, v} <- points, do: v) || all}
      end)

    %{caps: caps, points: points}
  end

  # The median context right after a compaction (a drop from 100k or more to under half), per
  # agent kind: what a compacted resume reads.
  defp compacted(db) do
    rows =
      query(db, """
      SELECT coalesce(a.kind, 'delegate'), c.ctx FROM (
        SELECT agent, input + cache_read + cache_write AS ctx,
               lag(input + cache_read + cache_write)
                 OVER (PARTITION BY session_id ORDER BY at) AS prev
        FROM (SELECT *, row_number() OVER (PARTITION BY session_id, message_id
                                           ORDER BY written_at) AS n FROM turn_costs)
        WHERE n = 1 AND subagent IS NULL) c
      LEFT JOIN agents a ON a.name = c.agent
      WHERE c.prev >= 100000 AND c.ctx >= 20000 AND c.ctx < c.prev / 2
      """)

    by_kind = Enum.group_by(rows, &hd/1, &Enum.at(&1, 1))

    %{
      main: median(by_kind["main"] || []),
      delegate: median(by_kind["delegate"] || []),
      n: length(rows)
    }
  end

  # The week's demand per agent: hours (hour => {weight, context}) and its pace (busiest hour).
  defp demand(data) do
    data.messages
    |> Enum.filter(fn [_, at | _] -> at >= data.start and at < data.stop end)
    |> Enum.group_by(fn [_, _, name | _] -> name end)
    |> Map.new(fn {name, rows} ->
      hours =
        Enum.reduce(rows, %{}, fn [_, at, _, i, o, r, w], acc ->
          x = data.scale * weight(i, o, r, w)

          Map.update(acc, div(at - data.start, @hour), {x, i + r + w}, fn {d, c} ->
            {d + x, max(c, i + r + w)}
          end)
        end)

      {kind, parent} = Map.get(data.kinds, name, {"delegate", nil})
      pace = hours |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.max()
      {name, %{kind: kind, parent: parent, hours: hours, pace: pace}}
    end)
  end

  # Each main's home: mains by demand, largest first, each to the account with the most
  # allowance left after the homes so far.
  defp homes(agents, data) do
    agents
    |> Enum.filter(fn {_, ag} -> ag.kind == "main" end)
    |> Enum.map(fn {n, ag} ->
      {n, ag.hours |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.sum()}
    end)
    |> Enum.sort_by(fn {n, d} -> {-d, n} end)
    |> Enum.reduce({%{}, data.allowance.caps}, fn {n, d}, {homes, left} ->
      {a, _} = Enum.max_by(left, fn {a, l} -> {l, a} end)
      {Map.put(homes, n, a), Map.update!(left, a, &(&1 - d))}
    end)
    |> elem(0)
  end

  defp next_reset(data, account, t) do
    base = t - rem(t, @week) + data.readings[account].phase
    if base > t, do: base, else: base + @week
  end

  # What work may spend of an account: all of it, or all but the compaction reserve.
  defp limit(s, a), do: s.caps[a] * if(s.compact == :none, do: 1, else: 1 - @reserve)

  # The rule's account among those with room, or nil. `why` is :start or :move.
  defp pick(s, data, key, why) do
    room = Enum.filter(data.order, &(s.used[&1] < limit(s, &1)))
    left = fn a -> s.caps[a] - s.used[a] end
    most = fn among -> Enum.max_by(among, left, fn -> nil end) end
    soonest = fn among -> Enum.min_by(among, &next_reset(data, &1, s.t), fn -> nil end) end

    soonest_room = fn ->
      case Enum.filter(room, &(left.(&1) >= @hysteresis * s.caps[&1])) do
        [] -> soonest.(room)
        roomy -> soonest.(roomy)
      end
    end

    case s.rule do
      :most_room ->
        most.(room)

      :soonest ->
        soonest.(room)

      :soonest_room ->
        soonest_room.()

      # Starts spend the soonest-expiring room; moves go to the most room.
      :start_soonest ->
        if why == :start, do: soonest_room.(), else: most.(room)

      :home ->
        home = s.homes[key.home]
        if home in room, do: home, else: most.(room)
    end
  end

  defp simulate(data, agents, rule, compact) do
    zero = %{
      moves_main: 0,
      moves_delegate: 0,
      reread: 0,
      move_weight: 0.0,
      compactions: 0,
      refused: 0,
      inherited: 0,
      haiku_new: 0,
      wasted: 0.0,
      held_hours: 0,
      served: 0.0
    }

    s = %{
      t: data.start,
      rule: rule,
      compact: compact,
      caps: data.allowance.caps,
      compacted: data.compacted,
      used: Map.new(data.order, &{&1, 0.0}),
      homes: homes(agents, data),
      at: %{},
      pending: %{},
      context: %{},
      week: zero
    }

    {_, weeks} =
      Enum.reduce(0..(@weeks - 1), {s, []}, fn w, {s, weeks} ->
        s = Enum.reduce(0..(7 * 24 - 1), s, &hour(&2, &1, w, agents, data))
        {%{s | week: zero}, [s.week | weeks]}
      end)

    measured = weeks |> Enum.reverse() |> Enum.drop(@warmup)
    Map.new(zero, fn {k, _} -> {k, Enum.sum(Enum.map(measured, & &1[k])) / length(measured)} end)
  end

  defp hour(s, h, w, agents, data) do
    t = data.start + (w * 7 * 24 + h) * @hour
    s = %{s | t: t}

    # The resets in this hour: what was left of the allowance expires.
    s =
      Enum.reduce(data.order, s, fn a, s ->
        if rem(rem(t - data.readings[a].phase, @week) + @week, @week) < @hour do
          week = Map.update!(s.week, :wasted, &(&1 + max(s.caps[a] - s.used[a], 0.0)))
          %{s | used: Map.put(s.used, a, 0.0), week: week}
        else
          s
        end
      end)

    # This hour's demand joins each agent's pending work.
    s =
      Enum.reduce(agents, s, fn {name, ag}, s ->
        case ag.hours do
          %{^h => {d, c}} ->
            key = key(name, ag, w)

            %{
              s
              | pending:
                  Map.update(s.pending, key, {d, ag.pace}, fn {p, pace} -> {p + d, pace} end),
                context: Map.put(s.context, key, c)
            }

          _ ->
            s
        end
      end)

    # Each agent with pending work runs up to its pace.
    s =
      s.pending
      |> Enum.sort()
      |> Enum.reduce(s, fn {key, {p, pace}}, s ->
        d = min(p, pace)
        {s, left} = run(s, key, d, data, 0)
        pending = p - d + left
        s = if left > 0, do: update_in(s.week.held_hours, &(&1 + 1)), else: s
        s = update_in(s.week.served, &(&1 + d - left))

        if pending > 0,
          do: %{s | pending: Map.put(s.pending, key, {pending, pace})},
          else: %{s | pending: Map.delete(s.pending, key)}
      end)

    s
  end

  # A main keeps its identity across weeks; a delegate's week is its own. `home` names the main
  # whose home the rule uses: the delegate's parent.
  defp key(name, %{kind: "main"}, _w), do: %{id: name, kind: :main, home: name}
  defp key(name, ag, w), do: %{id: {name, w}, kind: :delegate, home: ag.parent}

  # Runs d on the agent's account, moving at its limit; answers the state and what is left.
  defp run(s, key, d, data, depth) do
    case Map.fetch(s.at, key) do
      :error ->
        case pick(s, data, key, :start) do
          nil -> {s, d}
          a -> run(%{s | at: Map.put(s.at, key, a)}, key, d, data, depth)
        end

      {:ok, a} ->
        room = max(limit(s, a) - s.used[a], 0.0)

        cond do
          d <= room ->
            {%{s | used: Map.update!(s.used, a, &(&1 + d))}, 0.0}

          depth > length(data.order) ->
            {%{s | used: Map.update!(s.used, a, &(&1 + room))}, d - room}

          true ->
            s = %{s | used: Map.update!(s.used, a, &(&1 + room))}

            case pick(s, data, key, :move) do
              nil -> {s, d - room}
              b -> s |> move(key, a, b) |> run(key, d - room, data, depth + 1)
            end
        end
    end
  end

  # A compaction turn's weight, in the session model's units. On the session's own model the
  # context is read from the warm cache. Haiku has no cache of this conversation, so it reads all
  # of it uncached, at Haiku's price: 1/40 of the session model's below 100k tokens of prompt and
  # 1/8 above (input and output alike), assuming usage weight follows the API price.
  defp compaction(:own, full), do: 0.1 * full + 5 * @summary

  defp compaction(:haiku, full) when full <= 100_000,
    do: 0.025 * full + 0.025 * 5 * @summary

  defp compaction(:haiku, full), do: 0.125 * full + 0.125 * 5 * @summary

  # What a move costs the new account when the old one cannot pay for a compaction: the session
  # model re-reads the whole conversation (:inherit), or Haiku compacts it there and the session
  # model reads the summary (:haiku_new). With Haiku as the compaction model the cheaper of the
  # two is taken, which is a rule by the conversation's size (see `crossover/1`).
  defp limited_move(:haiku, full, small) do
    inherit = 1.25 * full
    haiku = compaction(:haiku, full) + 1.25 * small
    if haiku < inherit, do: {:haiku_new, haiku, small}, else: {:inherit, inherit, full}
  end

  defp limited_move(_, full, _), do: {:inherit, 1.25 * full, full}

  # A move from a to b. The old account has room for the compaction: it compacts there, and b
  # reads the compacted conversation. It has some room but not enough: the limit arrives during
  # the compaction, the move is refused, the agent stays whole, and its retry takes the next case,
  # counted here as one move. It is limited: b pays, by `limited_move/3`.
  defp move(s, key, a, b) do
    full = if key.kind == :main, do: @main_move, else: Map.get(s.context, key, @main_move)
    small = min(full, s.compacted[key.kind] || full)
    left = max(s.caps[a] - s.used[a], 0.0)
    cost = if s.compact == :none, do: nil, else: compaction(s.compact, full)

    {kind, old, new, reread} =
      cond do
        cost == nil -> {:none, 0.0, 1.25 * full, full}
        left >= cost -> {:compacted, cost, 1.25 * small, small}
        true -> limited_move(s.compact, full, small) |> then(fn {k, w, r} -> {k, left, w, r} end)
      end

    counter = if key.kind == :main, do: :moves_main, else: :moves_delegate
    count = fn week, k, yes -> Map.update!(week, k, &(&1 + if(yes, do: 1, else: 0))) end

    week =
      s.week
      |> Map.update!(counter, &(&1 + 1))
      |> Map.update!(:reread, &(&1 + reread))
      |> Map.update!(:move_weight, &(&1 + old + new))
      |> count.(:compactions, kind == :compacted)
      |> count.(:refused, cost != nil and kind != :compacted and left > 0)
      |> count.(:inherited, cost != nil and kind == :inherit)
      |> count.(:haiku_new, kind == :haiku_new)

    used = s.used |> Map.update!(a, &(&1 + old)) |> Map.update!(b, &(&1 + new))
    %{s | at: Map.put(s.at, key, b), used: used, week: week}
  end

  # Case 2's two choices by conversation size, in the new account's units, with the compacted
  # size of a main: (i) inherit, the session model re-reads it all; (ii) Haiku compacts it there,
  # then the session model reads the summary. And case 1's compaction on the old account, on the
  # session's model with a warm cache against Haiku with none.
  defp crossover(data) do
    IO.puts("")

    IO.puts(
      "| chat, k tokens | (i) inherit, k | (ii) Haiku on new + summary, k | case 1: own model, warm, k | case 1: Haiku, cold, k |"
    )

    IO.puts("|---|---|---|---|---|")

    for x <- [40, 60, 74, 77, 80, 100, 101, 130, 160, 200] do
      full = x * 1000
      small = min(full, data.compacted.main)
      haiku = compaction(:haiku, full) + 1.25 * small
      k = &round(&1 / 1000)

      IO.puts(
        "| #{x} | #{k.(1.25 * full)} | #{k.(haiku)} | #{k.(compaction(:own, full))} | #{k.(compaction(:haiku, full))} |"
      )
    end
  end

  defp report(data, results) do
    day = &(&1 |> DateTime.from_unix!() |> DateTime.to_iso8601())
    total_cap = data.allowance.caps |> Map.values() |> Enum.sum()
    pct = &Float.round(100 * &1 / total_cap, 2)
    m = &round(&1 / 1.0e6)

    IO.puts(
      "Replayed week: #{day.(data.start)} to #{day.(data.stop)}; #{@weeks - @warmup} weeks measured after #{@warmup} weeks of warm-up"
    )

    IO.puts("turn_costs complete from: #{day.(data.began)}")

    for a <- data.order do
      r = data.readings[a]
      pts = for {^a, k, v} <- data.allowance.points, do: "#{k} #{m.(v)}M"

      IO.puts(
        "Account #{data.labels[a]}: resets #{r.resets |> DateTime.from_unix!() |> Calendar.strftime("%a %H:%M")} UTC, " <>
          "allowance #{m.(data.allowance.caps[a])}M (#{Enum.join(pts, ", ")})"
      )
    end

    week =
      for [_, at, _, i, o, r, w] <- data.messages,
          at >= data.start and at < data.stop,
          reduce: 0.0 do
        sum -> sum + data.scale * weight(i, o, r, w)
      end

    IO.puts("Week's demand (recorded x #{data.scale}): #{pct.(week)}% of the three allowances")

    IO.puts(
      "Compacted context (median of #{data.compacted.n} compactions): main #{data.compacted.main}, delegate #{data.compacted.delegate} tokens"
    )

    IO.puts("Moves recorded live in the replayed week: #{data.live_moves}")
    IO.puts("")

    IO.puts(
      "| rule | compaction model | main moves/wk | delegate moves/wk | session model's uncached re-read/wk | move cost, % of allowance | case 1 compactions/wk | refused/wk | case 2 inherit/wk | case 2 Haiku on new/wk | expired unused, % | held agent-hours/wk | work run, % of demand |"
    )

    IO.puts("|---|---|---|---|---|---|---|---|---|---|---|---|---|")

    for {rule, compact, r} <- results do
      IO.puts(
        "| #{rule} | #{compact} | #{f(r.moves_main)} | #{f(r.moves_delegate)} | " <>
          "#{Float.round(r.reread / 1.0e6, 1)}M | #{pct.(r.move_weight)} | " <>
          "#{f(r.compactions)} | #{f(r.refused)} | #{f(r.inherited)} | #{f(r.haiku_new)} | " <>
          "#{pct.(r.wasted)} | #{f(r.held_hours)} | #{Float.round(100 * r.served / week, 1)} |"
      )
    end

    crossover(data)
  end

  defp f(x), do: x |> Kernel./(1) |> Float.round(1) |> to_string()
end

AccountPickSim.main(System.argv())
