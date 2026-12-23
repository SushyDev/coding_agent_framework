defmodule CodingAgentFramework.UsageSetup do
  @moduledoc """
  The setup `UsageTest` and `UsageSourceTest` share: a `Usage` over `Accounts` in the test's own
  directory, the test's "now", and the weekly window Claude Code hands its status line.

  It compiles only for tests. It lives in `caf_usage`, not `caf_test`, because it uses `Usage`,
  and `caf_test` may not use an app above it.

      %{accounts: accounts, usage: usage, db: db} = UsageSetup.start(["work"])
  """

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Accounts, Usage}

  @doc "The tests' fixed now, in Unix seconds."
  def now, do: 1_800_000_000

  @doc "The status line's JSON for a weekly window `used` percent full that resets at `resets_at`."
  def week(used, resets_at),
    do: %{
      "rate_limits" => %{"seven_day" => %{"used_percentage" => used, "resets_at" => resets_at}}
    }

  @doc """
  `week/2` as the session `session` writes it, `api_ms` its time in the API so far, with the
  five-hour window `five` (`{used, resets_at}`) when given.
  """
  def week_of(session, api_ms, used, resets_at, five \\ nil) do
    text = week(used, resets_at)

    text =
      Map.merge(text, %{"session_id" => session, "cost" => %{"total_api_duration_ms" => api_ms}})

    with {used, at} <- five,
         do:
           put_in(text, ["rate_limits", "five_hour"], %{
             "used_percentage" => used,
             "resets_at" => at
           }),
         else: (nil -> text)
  end

  @doc """
  `Accounts` of `names` and a `Usage` over them on host `h`; its cues come to the caller. Its
  file is option `db:`, by default a new one.
  """
  def start(names, opts \\ []) do
    # A quote in the home's path shows the status line command quotes its words.
    {:ok, accounts} = Accounts.new(Path.join(test_dir(), "caf o'home"), names)
    me = self()
    {db, opts} = Keyword.pop_lazy(opts, :db, fn -> Path.join(test_dir(), "usage.db") end)

    {:ok, usage} =
      Usage.start_link([accounts: accounts, host: "h", db: db, notify: &send(me, &1)] ++ opts)

    %{accounts: accounts, usage: usage, db: db}
  end
end
