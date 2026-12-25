defmodule CodingAgentFramework.SessionsLaunchSettingsTest do
  @moduledoc """
  F-895: every start gives its session a settings file of its own, and the agent row keeps the
  live settings that file held, written before the process runs.
  """
  use ExUnit.Case, async: true

  # A stop's exit press bound, the tree's `press:` (F-828b).
  @press 60_000

  import CodingAgentFramework.SessionsSetup
  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Accounts.LiveKeys

  alias CodingAgentFramework.{
    Accounts,
    ClaudeStandIn,
    HeadlessStandIn,
    ScreenStandIn,
    Sessions,
    SessionsSetup
  }

  alias CodingAgentFramework.Sessions.{Agents, Table}

  setup {SessionsSetup, :sessions}

  @secret "s3cr3t"

  setup ctx do
    {:ok, accounts} = Accounts.new(Path.join(ctx.dir, "home"), ["work"])
    ctx = Map.put(ctx, :accounts, accounts)
    declare(ctx, false)
    {:ok, accounts: accounts}
  end

  test "a main session with no settings of its own runs on its own file, and its row keeps the live keys",
       ctx do
    launch = Keyword.put(launch(ctx, :at_start), :claude, ScreenStandIn.write!(ctx.dir))
    assert {:ok, _} = Sessions.start(ctx.sessions, "m1", ctx.account, launch)

    assert {:ok, [argv]} =
             await(fn ->
               with [_ | _] = all <- ScreenStandIn.argvs(ctx.dir), do: {:ok, all}
             end)

    assert Enum.member?(Enum.chunk_every(argv, 2, 1), ["--settings", own(ctx, "m1")])

    assert %{"idleCompaction" => false} = recorded(ctx, "m1")
    assert recorded(ctx, "m1") == live(own(ctx, "m1"))

    # The file's hooks carry the secret; the row has the live keys alone.
    assert File.read!(own(ctx, "m1")) =~ @secret
    text = Table.get(ctx.table, "test", "m1").launch_settings
    refute text =~ @secret
    assert Map.keys(JSON.decode!(text)) -- LiveKeys.keys() == []
  end

  test "the record is in the row while the start still waits for its process", ctx do
    launch = launch(ctx, :on_go)
    start = Task.async(fn -> Sessions.start(ctx.sessions, "m1", ctx.account, launch) end)

    assert {:ok, %{launch_settings: text}} =
             await(fn ->
               with %{status: "starting"} = row <- Table.get(ctx.table, "test", "m1"),
                    do: {:ok, row}
             end)

    assert %{"idleCompaction" => false} = JSON.decode!(text)

    # The stand-in writes its session file only once told to, so the start is held here.
    assert {:ok, _} =
             await(fn ->
               with %{viewer: "open"} = row <- Table.get(ctx.table, "test", "m1"), do: {:ok, row}
             end)

    assert {:ok, :sent} = SessionsSetup.type(ctx, "m1", "go")
    assert {:ok, _} = Task.await(start, 60_000)
  end

  test "a session's own value is the one recorded, for each kind of start", ctx do
    own = [options: %{settings: %{"idleCompaction" => true}}]
    main = in_folder(ctx, "m1")
    assert {:ok, _} = Sessions.start(ctx.sessions, "m1", ctx.account, main ++ own)

    child = Keyword.merge(in_folder(ctx, "i1"), kind: :delegate, parent: "m1")
    assert {:ok, _} = Sessions.start(ctx.sessions, "i1", ctx.account, child)

    headless = headless(ctx, :on_message)
    assert {:ok, %{session_id: id}} = Sessions.start(ctx.sessions, "d1", ctx.account, headless)

    assert Enum.member?(Enum.chunk_every(HeadlessStandIn.argv(ctx.dir, id), 2, 1), [
             "--settings",
             own(ctx, "d1")
           ])

    assert %{"idleCompaction" => true} = recorded(ctx, "m1")
    assert %{"idleCompaction" => false} = recorded(ctx, "i1")
    assert %{"idleCompaction" => false} = recorded(ctx, "d1")
    for name <- ~w(m1 i1 d1), do: assert(recorded(ctx, name) == live(own(ctx, name)))
  end

  test "a changed account file leaves the record as it was, and a resume writes a new one",
       ctx do
    launch = in_folder(ctx, "m1")
    assert {:ok, _} = Sessions.start(ctx.sessions, "m1", ctx.account, launch)
    %{session_id: id} = Table.get(ctx.table, "test", "m1")

    # As a tree start does: the account's files, then each live agent's own file.
    declare(ctx, true)
    {:ok, agents} = Agents.open(ctx.opts[:db], "test")
    assert {:ok, %{rebuilt: ["m1"]}} = Sessions.rebuild_settings(agents, ctx.accounts, nil, nil)
    assert %{"idleCompaction" => true} = live(own(ctx, "m1"))
    # The process never reads that file again, so the row still says what it runs.
    assert %{"idleCompaction" => false} = recorded(ctx, "m1")

    assert {:ok, :stopped} = Sessions.stop(ctx.sessions, "m1", press: @press)
    assert {:ok, _} = Sessions.resume(ctx.sessions, "m1", ctx.account, id, launch)
    assert %{"idleCompaction" => true} = recorded(ctx, "m1")
    # One file per name: a resume writes over the last start's.
    assert ["m1.settings.json"] = File.ls!(Path.dirname(own(ctx, "m1")))
  end

  test "a row an earlier build wrote is not recorded, which is not an empty record" do
    path = Path.join(test_dir(), "before-launch-settings.db")
    {:ok, old} = Table.open(path)
    row = %{host: "h", name: "old", socket: "old", launch_settings: "{}"}
    Table.starting(old, row)
    assert Agents.launch_settings(Table.get(old, "h", "old")) == {:ok, %{}}
    :ok = Exqlite.Sqlite3.execute(old, "ALTER TABLE agents DROP COLUMN launch_settings")
    Exqlite.Sqlite3.close(old)

    {:ok, db} = Table.open(path)

    assert Agents.launch_settings(Table.get(db, "h", "old")) ==
             {:unknown, :not_recorded_at_start}
  end

  # The account's files as a tree start writes them, each kind declaring `idleCompaction`: a key
  # a kind declares stays in its launch file.
  defp declare(ctx, value) do
    kind = %{"idleCompaction" => value}
    opts = %{by_kind: %{main: kind, delegate: kind}, intake: %{port: 4790, secret: @secret}}
    assert {:ok, _} = Accounts.prepare(ctx.accounts, "work", opts)
  end

  defp recorded(ctx, name) do
    assert {:ok, live} = Agents.launch_settings(Table.get(ctx.table, "test", name))
    live
  end

  defp own(ctx, name),
    do: Path.join(ctx.account.config_dir, "framework/agents/#{name}.settings.json")

  defp live(path), do: path |> File.read!() |> JSON.decode!() |> Map.take(LiveKeys.keys())

  # A stand-in in a folder of its own, its cwd, so several run side by side.
  defp in_folder(ctx, name) do
    dir = Path.join(ctx.dir, name)
    File.mkdir_p!(dir)
    Keyword.merge(launch(ctx, :at_start), claude: ClaudeStandIn.write!(dir, :at_start), cwd: dir)
  end
end
