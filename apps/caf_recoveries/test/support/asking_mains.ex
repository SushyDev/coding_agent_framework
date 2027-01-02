defmodule CodingAgentFramework.AskingMains do
  @moduledoc """
  A real `Mains` over a test's own rows, for the tests of F-1093 in the apps above it: a main
  session's own account `work` is not logged in and another, `spare`, is. Its `Sessions` and `Mailbox`
  are the test's process, which answers nothing: a resume that asks a person calls neither.
  """

  alias CodingAgentFramework.{Accounts, Mains, TestHost, Usage}

  @doc """
  Starts one in `dir` on the store `db`, its project `app` cloned. `login` answers an account's
  login check: `:ok`, or its refusal.
  """
  @spec start!(String.t(), String.t(), (String.t() -> :ok | {:refused, term})) :: pid
  def start!(dir, db, login \\ &login/1) do
    {:ok, accounts} = Accounts.new(Path.join(dir, "home"), ["work", "spare"])
    {:ok, _} = Accounts.prepare(accounts, "spare", %{})
    {:ok, file} = Accounts.usage_file(accounts, "spare")
    week = %{"seven_day" => %{"used_percentage" => 5, "resets_at" => 4_000_000_000}}
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, JSON.encode!(%{"rate_limits" => week}))
    usage_opts = [accounts: accounts, host: "test", db: Path.join(dir, "usage.db")]
    {:ok, usage} = Usage.start_link(usage_opts)
    {:ok, _} = Usage.read(usage)

    origin = Path.join(dir, "origin")
    git!(dir, ["init", "-q", "-b", "main", origin])
    as = ["-c", "user.name=t", "-c", "user.email=t@t"]
    git!(dir, ["-C", origin] ++ as ++ ["commit", "-qm", "init", "--allow-empty"])
    project = %{origin: origin, trunk: "main", setup: [], setup_timeout: 1, env: %{"HOME" => dir}}

    usable = fn name -> with :ok <- login.(name), do: Accounts.ready(accounts, name) end

    {:ok, mains} =
      Mains.start_link(
        host: "test",
        home: dir,
        db: db,
        sessions_db: db,
        programs: TestHost.programs(),
        reaper: nil,
        sessions: self(),
        mailbox: self(),
        usage: usage,
        accounts: accounts,
        projects: %{"app" => project},
        mains: %{},
        usable: usable,
        interval: 100
      )

    ready = fn ->
      case Mains.checkout(mains, "app") do
        {:ok, %{state: "ready"}} = ready -> ready
        other -> {:waiting, other}
      end
    end

    {:ok, _} = TestHost.await(ready)
    mains
  end

  @doc "The login check where `work` alone is logged out."
  @spec login(String.t()) :: :ok | {:refused, term}
  def login("work"), do: {:refused, {:login, :logged_out}}
  def login(_account), do: :ok

  defp git!(dir, args) do
    env = ["-i", "HOME=#{dir}", TestHost.program!(:git) | args]
    {_out, 0} = System.cmd(TestHost.program!(:env), env, stderr_to_stdout: true)
  end
end
