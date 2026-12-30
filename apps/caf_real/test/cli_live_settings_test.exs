# Which settings written into the account's `settings.json` reach a session already running
# (F-895), on the Claude Code `CAF_CLAUDE` names. It records; it asserts only that each session
# ran, and that each control compacted. Tagged `cli: :record`, so `mix test.cli` leaves it out. Run the short tests, then the
# pair that takes about an hour, once per release:
#
#     CAF_CLI_RECORDS=<dir> mix test --only live_settings:short apps/caf_real/test/cli_live_settings_test.exs
#     CAF_CLI_RECORDS=<dir> mix test --only live_settings:hour apps/caf_real/test/cli_live_settings_test.exs
defmodule CodingAgentFramework.Cli.LiveSettings do
  import CodingAgentFramework.CliCase
  import CodingAgentFramework.RealCase

  alias CodingAgentFramework.Example.Run
  alias CodingAgentFramework.Intake.Table
  alias CodingAgentFramework.{ScriptedApi, TestHost}

  # Over the smallest window (100,000) and under the point where the CLI compacts by itself.
  @context 150_000

  def script(big \\ {:text, "Big answer.", @context}) do
    %{
      "small" => [{:text, "Small answer."}],
      "big" => [big],
      "next" => [{:text, "Next answer.", @context}]
    }
  end

  # The tree's launch files carry no window, so only the account's `settings.json` sets one, but
  # with `window: :launch` they keep the default 300,000. `drop:` names more keys to leave out.
  def start!(name, opts \\ []) do
    {window, opts} = Keyword.pop(opts, :window)
    {drop, opts} = Keyword.pop(opts, :drop, [])
    {cached, opts} = Keyword.pop(opts, :cached, false)
    drop = if window == :launch, do: drop, else: ["autoCompactWindow" | drop]
    adjust = &%{&1 | claude_settings: Map.drop(&1.claude_settings, drop)}
    warm = {:usage, {:cached, @context}, {:text, "Big answer."}}
    script = if cached, do: script(warm), else: script()
    ctx = start_cli_tree!(name, script, [adjust: adjust] ++ opts)
    record(ctx, "release", version())
    ctx
  end

  # One main with a large context, its second turn ended: Claude Code compacts no conversation of
  # one round, whatever its size.
  def main!(ctx) do
    mains = Run.parts(ctx.run).mains

    await!(
      ctx,
      "the checkout",
      fn ->
        case CodingAgentFramework.Mains.checkout(mains, ctx.project) do
          {:ok, %{branch: "main"} = row} -> {:ok, row}
          other -> {:not_yet, other}
        end
      end,
      120_000
    )

    op(ctx, :start_main, [ctx.project, ctx.main, "go small", "sonnet"])
    answer_trust(ctx, ctx.main)
    shown!(ctx, "Small answer.")
    await_state!(ctx, ctx.main, "idle", 120_000)
    type!(ctx, ctx.main, "go big")
    shown!(ctx, "Big answer.")
    await_state!(ctx, ctx.main, "idle", 120_000)
  end

  # Merges `keys` into the JSON file at `path` as the framework writes one: whole, then renamed.
  # Answers the time before the write, in ms.
  def merge!(path, keys) do
    at = System.os_time(:millisecond)
    settings = if File.exists?(path), do: JSON.decode!(File.read!(path)), else: %{}
    File.write!(path <> ".tmp", JSON.encode!(Map.merge(settings, keys)))
    File.rename!(path <> ".tmp", path)
    at
  end

  def user_file(ctx), do: Path.join(config_dir(ctx, account(ctx)), "settings.json")

  def own_file(ctx),
    do: Path.join(config_dir(ctx, account(ctx)), "framework/agents/#{ctx.main}.settings.json")

  # The main's `ConfigChange` posts since `since`, waited for up to 20 s; `[]` when none came.
  def posts(ctx, since) do
    {:ok, db} = Table.open(Path.join(ctx.home, "caf.db"))
    row = row(ctx, ctx.main)

    await_some(
      fn ->
        case Table.config_changes(db, ctx.config.workstation, row.account, row.session_id, since) do
          {:ok, posts} -> posts
          :unread -> []
        end
      end,
      20_000
    )
  end

  # The compaction requests the scripted model served.
  def compactions(ctx),
    do: Enum.count(ScriptedApi.requests(ctx.api), &(&1.scenario == "compact"))

  # Waits up to `ms` for a compaction request: how many came, and whether the wait ran out. It says
  # every five minutes that it still waits, as a runner may take a silent run for a stuck one.
  def await_compaction(ctx, ms) do
    check = fn ->
      if (n = compactions(ctx)) > 0, do: {:ok, n}, else: {:not_yet, n}
    end

    part = min(ms, 5 * 60_000)

    case TestHost.await_or_timeout(check, part) do
      {:timeout, _} when ms > part ->
        IO.puts("no compaction yet, for at most #{div(ms - part, 60_000)} more minutes")
        await_compaction(ctx, ms - part)

      result ->
        result
    end
  end

  # Waits for `text` on the screen. Auto mode's check cannot reach the scripted server, so the
  # CLI may first offer to leave auto mode: Enter stays.
  def shown!(ctx, text) do
    await!(
      ctx,
      "the screen shows #{text}",
      fn ->
        screen = capture(ctx, ctx.main)

        cond do
          screen =~ text -> {:ok, :shown}
          screen =~ "Enter to stay in auto mode" -> {:not_yet, keys(ctx, ["Enter"])}
          true -> {:not_yet, :running}
        end
      end,
      180_000
    )
  end

  # `/config`'s screen, searched for the row named `label`, then `act` on it, then closed.
  def panel(ctx, act \\ fn -> :ok end, label \\ "idle compaction") do
    row = Regex.compile!(label, "i")
    type!(ctx, ctx.main, "/config")
    opened = settle(ctx, ~r/Config/)
    keys(ctx, ["-l", label |> String.split() |> hd()])
    found = settle(ctx, row)
    act.()
    acted = settle(ctx, row)
    close(ctx, row, 4)
    "--- opened\n#{opened}\n--- searched\n#{found}\n--- at its close\n#{acted}\n"
  end

  def keys(ctx, keys) do
    args = ["-S", Path.join(ctx.home, "tmux.sock"), "send-keys", "-t", "=#{ctx.main}:"]
    {_, 0} = System.cmd(TestHost.program!(:tmux), args ++ keys)
    :sent
  end

  # The screen once it matches, or as it is after 5 s: what it shows is the record.
  defp settle(ctx, pattern) do
    check = fn ->
      screen = capture(ctx, ctx.main)
      if screen =~ pattern, do: {:ok, screen}, else: {:not_yet, screen}
    end

    {_, screen} = TestHost.await_or_timeout(check, TestHost.scaled(5_000))
    screen
  end

  # Escape, one at a time and only while the panel shows: two on an empty prompt open a menu.
  defp close(_ctx, _row, 0), do: :ok

  defp close(ctx, row, left) do
    before = capture(ctx, ctx.main)

    if before =~ row or before =~ ~r/Esc to/i do
      keys(ctx, ["Escape"])

      TestHost.await_or_timeout(
        fn -> if capture(ctx, ctx.main) == before, do: {:not_yet, :same}, else: {:ok, :drawn} end,
        TestHost.scaled(2_000)
      )

      close(ctx, row, left - 1)
    end
  end

  defp account(ctx), do: row(ctx, ctx.main).account

  defp version do
    {out, 0} = System.cmd(System.fetch_env!("CAF_CLAUDE"), ["--version"])
    out
  end
end

defmodule CodingAgentFramework.Cli.LiveSettingsTest do
  use CodingAgentFramework.CliCase, async: true

  import CodingAgentFramework.Cli.LiveSettings
  import CodingAgentFramework.TestHost, only: [scaled: 1]

  @moduletag cli: :record, live_settings: :short

  test "idleCompaction: what /config shows, and which posts come, as the files change" do
    ctx = start!("idle-key")
    main!(ctx)
    record(ctx, "0-before", panel(ctx))

    for {name, value} <- [{"1-user-false", false}, {"2-user-true", true}] do
      at = merge!(user_file(ctx), %{"idleCompaction" => value})
      note(ctx, name, posts(ctx, at), panel(ctx))
    end

    # A write that changes nothing, then a change taken back at once: does either post?
    at = merge!(user_file(ctx), %{"idleCompaction" => true})
    note(ctx, "2b-same-content", posts(ctx, at), "")
    at = merge!(user_file(ctx), %{"idleCompaction" => false})
    merge!(user_file(ctx), %{"idleCompaction" => true})
    note(ctx, "2c-false-and-back", posts(ctx, at), "")

    # The launch file says false and `settings.json` true: a change of the launch file alone,
    # then of the watched file too. Does the running session read the launch file again?
    at = merge!(own_file(ctx), %{"idleCompaction" => false})
    note(ctx, "3-launch-file-false", posts(ctx, at), panel(ctx))
    at = merge!(user_file(ctx), %{"awaySummaryEnabled" => true})
    note(ctx, "4-then-user-changed", posts(ctx, at), panel(ctx))

    # The session's own write: the row toggled in `/config`. Does it post its own change?
    merge!(own_file(ctx), %{"idleCompaction" => true})
    at = System.os_time(:millisecond)
    toggled = panel(ctx, fn -> toggle(ctx, File.read!(user_file(ctx))) end)
    file = File.read!(user_file(ctx))
    note(ctx, "5-toggled-in-config", posts(ctx, at), toggled <> "--- settings.json\n" <> file)
  end

  for {name, first} <- [{"control", :window}, {"live", :main}] do
    test "autoCompactWindow, #{name}: does the next prompt compact?" do
      ctx = start!("window-#{unquote(name)}")
      window = %{"autoCompactWindow" => 100_000}

      # The main runs on the first account; the control's file is written before it starts.
      if unquote(first) == :window,
        do: merge!(Path.join(config_dir(ctx, "one"), "settings.json"), window)

      main!(ctx)
      before = compactions(ctx)
      at = merge!(user_file(ctx), window)
      posts = posts(ctx, at)
      type!(ctx, ctx.main, "go next")
      result = await_compaction(ctx, 60_000)
      note(ctx, "window", posts, "before: #{before}\nafter the prompt: #{inspect(result)}\n")
      record_screen!(ctx, ctx.main, "window-screen", "after the next prompt")

      # The control's window is in force from the start: without its compaction this proves nothing.
      if unquote(first) == :window, do: assert({:ok, _} = result)
    end
  end

  # A person's `/autocompact` is saved per model in `settings.json`. Which window holds then: it,
  # or the 300,000 declared in the same file, or in the launch file?
  for place <- [:user, :launch] do
    test "/autocompact 100k over 300,000 in the #{place} file: does the next prompt compact?" do
      place = unquote(place)
      ctx = start!("window-model-#{place}", window: place)

      declare(ctx, place)
      main!(ctx)
      before = compactions(ctx)
      at = System.os_time(:millisecond)
      type!(ctx, ctx.main, "/autocompact 100k")
      posts = posts(ctx, at)
      record_screen!(ctx, ctx.main, "autocompact", "after /autocompact 100k")
      file = File.read!(user_file(ctx))
      type!(ctx, ctx.main, "go next")
      result = await_compaction(ctx, 60_000)
      text = "before: #{before}\nafter the prompt: #{inspect(result)}\nsettings.json: #{file}\n"
      note(ctx, "window-model", posts, text)
      record_screen!(ctx, ctx.main, "window-model-screen", "after the next prompt")
    end
  end

  # The other defaults, out of the launch file. `/config` has a row for two of them; the survey
  # has none, so only its posts are recorded.
  test "the survey, the recap and the keyword: which posts come, and what /config shows" do
    recap = {"awaySummaryEnabled", "session recap"}
    keyword = {"workflowKeywordTriggerEnabled", "ultracode keyword"}

    ctx =
      start!("other-keys",
        drop: ["feedbackSurveyRate" | Enum.map([recap, keyword], &elem(&1, 0))]
      )

    main!(ctx)
    at = merge!(user_file(ctx), %{"feedbackSurveyRate" => 0})
    note(ctx, "feedbackSurveyRate", posts(ctx, at), "")

    for {key, label} <- [recap, keyword] do
      note(ctx, "#{key}-before", [], panel(ctx, fn -> :ok end, label))

      for value <- [false, true] do
        at = merge!(user_file(ctx), %{key => value})
        note(ctx, "#{key}-#{value}", posts(ctx, at), panel(ctx, fn -> :ok end, label))
      end
    end
  end

  # The declared window in `settings.json`; the launch file has it from the tree's config.
  defp declare(ctx, :user) do
    path = Path.join(config_dir(ctx, "one"), "settings.json")
    merge!(path, %{"autoCompactWindow" => 300_000})
  end

  defp declare(_ctx, :launch), do: :ok

  # Enter may toggle the row or only leave the search box: Space follows only when the file did
  # not change within 3 s.
  defp toggle(ctx, before) do
    for key <- ["Enter", "Space"], File.read!(user_file(ctx)) == before do
      keys(ctx, [key])

      CodingAgentFramework.TestHost.await_or_timeout(
        fn ->
          if File.read!(user_file(ctx)) == before, do: {:not_yet, :same}, else: {:ok, key}
        end,
        scaled(3_000)
      )
    end
  end

  # Printed too: the run may go to another host, whose records do not come back.
  defp note(ctx, name, posts, text) do
    text = "posts: #{inspect(posts, limit: :infinity)}\n#{text}"
    IO.puts("#{ctx.project} #{name}, #{text}")
    record(ctx, name, text)
  end
end

# Two modules, so the two sessions wait out the same hour. The CLI compacts an idle session at
# 90 % of a one-hour prompt cache, about 54 minutes after its last turn.
for {module, change} <- [{IdleControlTest, nil}, {IdleTurnedOffTest, false}] do
  defmodule Module.concat(CodingAgentFramework.Cli, module) do
    use CodingAgentFramework.CliCase, async: true

    import CodingAgentFramework.Cli.LiveSettings

    @moduletag cli: :record, live_settings: :hour
    @moduletag timeout: 5_400_000
    @change change

    test "idleCompaction over an idle hour, changed to #{inspect(change)} while it runs" do
      name = if @change == nil, do: "idle-control", else: "idle-off"
      # With no cached tokens in the last answer, the CLI never sets the hour's timer.
      env = [{"CLAUDE_CODE_IDLE_COMPACT_MIN_TOKENS", "100000"}]
      ctx = start!(name, cached: true, env: env)
      one = Path.join(config_dir(ctx, "one"), "settings.json")
      merge!(one, %{"idleCompaction" => true, "promptCacheTtl" => "1h"})
      main!(ctx)

      posts =
        if @change == nil,
          do: [],
          else: posts(ctx, merge!(user_file(ctx), %{"idleCompaction" => @change}))

      result = await_compaction(ctx, 62 * 60_000)
      record(ctx, "idle", "posts: #{inspect(posts)}\ncompaction: #{inspect(result)}\n")
      # The run may go to another host, whose records do not come back: its output does.
      IO.puts("#{name} on #{release()}: compaction #{inspect(result)}, posts #{inspect(posts)}")
      record_screen!(ctx, ctx.main, "idle-screen", "after the idle hour")
      # Without the control's compaction the other session's quiet hour proves nothing.
      if @change == nil, do: assert({:ok, _} = result)
    end
  end
end

# A main restarted in place for a declared setting (F-895), on the Claude Code `CAF_CLAUDE` names:
# the queue asks for it by itself, and what the next turn sends is compared with the turn before.
# The prompt cache serves a request only as far as it starts with the same bytes as an earlier one,
# so the record says how many bytes a restart leaves the same. Tagged `cli: :record`, so
# `mix test.cli` leaves it out. Run it with `--only settings_restart`.
defmodule CodingAgentFramework.Cli.SettingsRestartTest do
  use CodingAgentFramework.CliCase, async: true

  import CodingAgentFramework.Cli.LiveSettings, only: [main!: 1, shown!: 2]

  @moduletag cli: :record, settings_restart: true

  @key "autoCompactWindow"

  test "a new window restarts the idle main once, and the next request's prefix is recorded" do
    script = %{
      "small" => [{:text, "Small answer."}],
      "big" => [{:text, "Big answer."}],
      "before" => [{:text, "Before the restart."}],
      "after" => [{:text, "After the restart."}]
    }

    ctx = start_cli_tree!("settings-restart", script, sent: true, adjust: &handed_over/1)
    main!(ctx)
    turn!(ctx, "go before", "Before the restart.")
    %{pid: old, session_id: sid} = row(ctx, ctx.main)

    settings = Map.put(ctx.config.claude_settings, @key, 450_000)
    instance = ctx.config.instance
    assert {:ok, _} = CodingAgentFramework.apply_settings(instance, settings, by: "test")

    await!(
      ctx,
      "the restart in place",
      fn ->
        case row(ctx, ctx.main) do
          %{pid: pid, move: nil, status: "running"} when pid != old -> {:ok, pid}
          row -> {:not_yet, {row.pid, row.move, row.status, state(ctx)}}
        end
      end,
      300_000
    )

    await!(
      ctx,
      "the main reads current",
      fn ->
        case state(ctx) do
          %{state: :current} = state -> {:ok, state}
          other -> {:not_yet, other}
        end
      end,
      120_000
    )

    assert %{session_id: ^sid, pid: new} = row(ctx, ctx.main)
    await_state!(ctx, ctx.main, "idle", 120_000)
    turn!(ctx, "go after", "After the restart.")
    # Judged current, it was not restarted again.
    assert %{pid: ^new} = row(ctx, ctx.main)

    [first, before, later] = for go <- ["go big", "go before", "go after"], do: sent!(ctx, go)
    text = "a turn in the same process:\n#{compare(first, before)}\n\n"
    text = text <> "the turn after the restart:\n#{compare(before, later)}\n"
    record(ctx, "prefix", text)
    IO.puts(text)
  end

  # The queue wants what runs already, so only the settings can ask.
  defp handed_over(c) do
    [main] = Map.keys(c.mains)
    agents = %{main => %{model: "claude-sonnet-5-5"}}
    %{c | handover: %{release: release(), agents: agents, settings: true}}
  end

  defp state(ctx) do
    {:ok, %{agents: agents}} = CodingAgentFramework.settings_state(ctx.config.instance)
    agents[ctx.main]
  end

  defp turn!(ctx, go, answer) do
    type!(ctx, ctx.main, go)
    shown!(ctx, answer)
    await_state!(ctx, ctx.main, "idle", 120_000)
  end

  # The main's request that asks `go`: its parts in the order the cache reads them,
  # each its place and its bytes. A `cache_control` mark moves with each turn and is no content, so
  # it is left out.
  defp sent!(ctx, go) do
    dir = Path.join(ctx.home, "sent")

    bodies = for file <- Enum.sort(File.ls!(dir)), do: decode(File.read!(Path.join(dir, file)))

    body =
      Enum.find(bodies, fn body ->
        get(body, "tools") not in [nil, []] and
          body |> last_turn() |> Enum.any?(&String.contains?(encode(&1), go))
      end)

    assert body, "no request for #{go}"

    parts =
      for part <- ["tools", "system", "messages"],
          {item, n} <- body |> get(part) |> List.wrap() |> Enum.with_index(1),
          {text, at} <- pieces(item, "#{part} #{n}"),
          do: {at, text}

    {options(body), parts}
  end

  # The messages after the last answer: more than one may follow a prompt.
  defp last_turn(body) do
    messages = Enum.reverse(get(body, "messages"))
    Enum.take_while(messages, &(get(&1, "role") != "assistant"))
  end

  # What a request says beside the three parts, by name.
  defp options({:object, fields}) do
    for {key, value} <- fields, key not in ~w(tools system messages), into: %{} do
      {key, encode(value)}
    end
  end

  # A message is compared block by block, so a difference is named by its block.
  defp pieces({:object, _} = item, at) do
    case get(item, "content") do
      blocks when is_list(blocks) ->
        for {block, n} <- Enum.with_index(blocks, 1),
            do: {get(item, "role") <> encode(block), "#{at}, block #{n}"}

      # A text alone is the same content as one text block.
      text when is_binary(text) ->
        block = {:object, [{"type", "text"}, {"text", text}]}
        [{get(item, "role") <> encode(block), "#{at}, block 1"}]

      nil ->
        [{encode(item), at}]
    end
  end

  defp pieces(text, at), do: [{encode(text), at}]

  defp compare({options, one}, {options_now, two}) do
    keys = Enum.uniq(Map.keys(options) ++ Map.keys(options_now))
    other = Enum.filter(keys, &(options[&1] != options_now[&1]))
    "options that differ: #{inspect(other)}\n" <> prefix(one, two)
  end

  defp prefix(one, two) do
    same = Enum.take_while(Enum.zip(one, two), fn {{_, a}, {_, b}} -> a == b end)
    n = length(same)
    size = fn parts -> parts |> Enum.map(fn {_, text} -> byte_size(text) end) |> Enum.sum() end
    head = "#{size.(Enum.take(one, n))} of #{size.(one)} bytes the same, of #{size.(two)} now"

    case {Enum.at(one, n), Enum.at(two, n)} do
      {nil, _} -> head <> "; the whole earlier request is a prefix"
      {{at, was}, now} -> head <> "; first other at #{at}\n#{differs(was, now)}"
    end
  end

  # Where two parts begin to differ, with some text around it.
  defp differs(was, nil), do: "  was: #{String.slice(was, 0, 300)}\n  now: nothing"

  defp differs(was, {_, now}) do
    at = max(:binary.longest_common_prefix([was, now]) - 60, 0)
    around = &(&1 |> binary_part(at, min(300, byte_size(&1) - at)) |> inspect())
    "  was: #{around.(was)}\n  now: #{around.(now)}"
  end

  # JSON with each object's keys in the order they were sent.
  defp decode(body) do
    object = fn fields, old -> {{:object, Enum.reverse(fields)}, old} end

    {value, :ok, ""} =
      JSON.decode(body, :ok, object_push: &[{&1, &2} | &3], object_finish: object)

    value
  end

  defp get({:object, fields}, key),
    do: with({_, value} <- List.keyfind(fields, key, 0), do: value)

  defp encode({:object, fields}) do
    fields = Enum.reject(fields, fn {key, _} -> key == "cache_control" end)
    "{" <> Enum.map_join(fields, ",", fn {k, v} -> encode(k) <> ":" <> encode(v) end) <> "}"
  end

  defp encode(list) when is_list(list), do: "[" <> Enum.map_join(list, ",", &encode/1) <> "]"
  defp encode(value), do: JSON.encode!(value)
end
