defmodule CodingAgentFramework.IntakeSetup do
  @moduledoc """
  The setup `IntakeTest` and `IntakeSourceTest` share: an `Intake` on a table in the test's own
  directory, and a hook event posted to it through `Intake.Plug` as Claude Code posts it.

  It compiles only for tests. It lives in `caf_intake`, not `caf_test`, because it uses
  `Intake`, and `caf_test` may not use an app above it.

      setup {CodingAgentFramework.IntakeSetup, :intake}
  """

  import CodingAgentFramework.TestHost
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias CodingAgentFramework.Intake
  alias CodingAgentFramework.Intake.Table

  @secret "s3cr3t"

  @doc "The secret each test's `Intake.Plug` checks."
  def secret, do: @secret

  @doc """
  An ExUnit setup: the test's `dir`, the Intake's `db`, and `start`, which starts an `Intake` on
  host `"h"` with the given options. The Intake's cues come to the test process.

  `start` returns once the start's settle has run, written or owed. It runs just after
  `init/1`, so a test that takes the store's lock at once would otherwise race it.
  """
  def intake(_context) do
    dir = test_dir()
    me = self()
    db = Path.join(dir, "intake.db")
    notify = &send(me, &1)

    start = fn opts ->
      intake = start_supervised!({Intake, [db: db, host: "h", notify: notify] ++ opts})
      # A system message runs after the continue, so its answer says the settle has run.
      _ = :sys.get_state(intake, scaled(10_000))
      intake
    end

    {:ok, db: db, dir: dir, start: start}
  end

  @doc "A hook body of `event` for session `s1`, with `extra` fields."
  def body(event, extra \\ %{}),
    do: JSON.encode!(Map.merge(%{"hook_event_name" => event, "session_id" => "s1"}, extra))

  @doc """
  Posts `body` to `intake` through `Intake.Plug`, by default to account `work` from the local
  address with the right secret; `opts` may set `:method`, `:path`, `:secret` and `:ip`.
  """
  def post(intake, body, opts \\ []) do
    Plug.Test.conn(
      Keyword.get(opts, :method, :post),
      Keyword.get(opts, :path, "/hooks/work"),
      body
    )
    |> Plug.Conn.put_req_header("x-caf-secret", Keyword.get(opts, :secret, @secret))
    |> Map.put(:remote_ip, Keyword.get(opts, :ip, {127, 0, 0, 1}))
    |> Intake.Plug.call(Intake.Plug.init(intake: intake, secret: @secret))
  end

  @doc "The rows of host `h` and account `work` in the table at `db`."
  def rows(db) do
    {:ok, db} = Table.open(db)
    {:ok, %{rows: rows}} = Table.rows(db, "h", "work")
    rows
  end

  @doc """
  The rows as `rows/1` reads them, once `intake` has ended the callback it was running. Intake
  sends a hook its response before it writes the hook's row (`release/5`), so a read of the
  file just after a post returns can find the row as it was before.
  """
  def rows(intake, db) do
    settled(intake)
    rows(db)
  end

  @doc """
  Returns once `intake` has ended the callback it was running: Intake takes this call only
  after it. A test calls it before it reads the file directly or stops Intake.
  """
  def settled(intake) do
    _ = :sys.get_state(intake, scaled(10_000))
    :ok
  end
end
