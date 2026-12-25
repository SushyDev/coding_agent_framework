defmodule CodingAgentFramework.SharedLogin do
  @moduledoc """
  Whether two config folders can use one Claude login (F-891, D): the measurement, as steps of
  `claude -p` in two folders that start with a copy of one login.

  A login file holds a token that runs the model for some hours and one that renews it. A renewal
  answers a new pair. What is not known is whether the old pair still works in the other folder.
  The steps ask that in order, and `run/4` answers what each gave:

  1. `both`: a turn in each folder, on the copies as they are. Both must answer, or the
     measurement says nothing;
  2. `first_renewed`: the first folder's token is marked expired, so its next turn renews it.
     `new_renewal_token` says whether the token that renews was replaced too;
  3. `second_on_old_token`: a turn in the second folder, whose copy is from before the renewal;
  4. `second_renewed`: the second folder's token is marked expired, so it renews with the old one;
  5. `first_after`: the first folder renews again, after the second one did.

  The two folders can share one login only if every step answers and each renewal is `:renewed`. A
  turn's answer is `:answered`, `:logged_out` or `{:failed, status}`. A step that renews answers
  `{turn, file}`, with what the login file holds after it: `:renewed`, `:blank` (the renewal was
  refused) or `:kept` (nothing was renewed). The turn alone is no proof: after a refused renewal
  2.1.322 still answers that one turn, and only the next one is logged out. No token is printed,
  logged or part of an answer.

  The login is spent by this: which copy is the last good one depends on the outcome. So it must
  be a spare one that nothing else uses, and it is not used after.

  Linux only. On macOS the login is in the Keychain, and a CLI started for a test opens its dialogs
  on the person's screen: `skip/0` leaves the tests out there, and `spare/1` refuses.
  """

  alias CodingAgentFramework.{Shell, TestHost}

  @file_name ".credentials.json"
  @marker "SPARE_LOGIN"
  @bound 180_000

  @doc "Why the tests are left out on this machine, or nil where they may run."
  def skip do
    if :os.type() == {:unix, :darwin},
      do: "macOS keeps the login in the Keychain; run it on a Linux host"
  end

  @doc """
  Whether folder `dir` holds a login these steps may spend: `:ok`, or `{:refused, reason}`. A
  person says that it is spare with an empty file `SPARE_LOGIN` in it. A folder in which a session
  ever ran (`projects`), or a login file that is a link, is refused whatever the marker says.
  """
  def spare(dir) do
    file = Path.join(dir, @file_name)

    cond do
      skip() != nil -> {:refused, :macos}
      Path.type(dir) != :absolute -> {:refused, :not_absolute}
      File.exists?(Path.join(dir, "projects")) -> {:refused, :sessions_ran_here}
      not File.regular?(Path.join(dir, @marker)) -> {:refused, :no_marker}
      not match?({:ok, %{type: :regular}}, File.lstat(file)) -> {:refused, :no_login_file}
      true -> :ok
    end
  end

  @doc """
  Moves the login of `from` into a first folder under `work`, copies it into a second, and runs the
  steps with the CLI `claude`. `vars` are more variables for it, as `[{name, value}]`.
  """
  def run(from, work, claude, vars \\ []) do
    :ok = spare(from)
    [one, two] = for name <- ~w(one two), do: folder!(Path.join(work, name))
    # Gone from its own folder first, so nobody takes it for a good login afterwards.
    File.cp!(Path.join(from, @file_name), Path.join(one, @file_name))
    File.rm!(Path.join(from, @file_name))
    File.cp!(Path.join(one, @file_name), Path.join(two, @file_name))
    for dir <- [one, two], do: File.chmod!(Path.join(dir, @file_name), 0o600)

    turn = &turn(&1, claude, vars)
    both = {turn.(one), turn.(two)}
    renew = fn dir -> {turn.(expire!(dir)), file(dir)} end
    before = renewal(one)
    first = renew.(one)

    %{
      both: both,
      first_renewed: first,
      new_renewal_token: file(one) == :renewed and renewal(one) != before,
      second_on_old_token: turn.(two),
      second_renewed: renew.(two),
      first_after: renew.(one)
    }
  end

  defp folder!(dir) do
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    File.write!(Path.join(dir, ".claude.json"), JSON.encode!(%{hasCompletedOnboarding: true}))
    dir
  end

  # One headless turn with an environment of its own, so no login of the caller's reaches it.
  defp turn(dir, claude, vars) do
    certs = for k <- ~w(SSL_CERT_FILE NODE_EXTRA_CA_CERTS), v = System.get_env(k), do: {k, v}

    given =
      [{"HOME", dir}, {"PATH", System.fetch_env!("PATH")}, {"CLAUDE_CONFIG_DIR", dir}] ++
        [{"DISABLE_AUTOUPDATER", "1"}] ++ certs ++ vars

    args =
      ["-c", "exec \"$0\" \"$@\" </dev/null", TestHost.program!(:env), "-i"] ++
        Enum.map(given, fn {k, v} -> "#{k}=#{v}" end) ++
        [claude, "-p", "Answer with one word. go ready", "--model", "haiku"] ++
        ~w(--output-format stream-json --verbose)

    case Shell.run(TestHost.host(), TestHost.program!(:sh), args, timeout: @bound, cd: dir) do
      {:ok, %{status: 0}} -> :answered
      {:ok, %{status: status, output: output}} -> failed(status, output)
      {:unknown, {:timeout, _}} -> {:failed, :timeout}
    end
  end

  # The turn's own word for a lost login (F-857), not its text: headless, the text differs from
  # the screen's.
  defp failed(status, output) do
    if output =~ ~s("error":"authentication_failed"), do: :logged_out, else: {:failed, status}
  end

  # The CLI renews a token whose time has passed before its next call. A refused renewal blanks
  # the tokens and keeps the file (`docs/cli-screens.md`, S-66).
  defp expire!(dir) do
    file = Path.join(dir, @file_name)
    login = put_in(JSON.decode!(File.read!(file)), ["claudeAiOauth", "expiresAt"], 1)
    File.write!(file, JSON.encode!(login))
    dir
  end

  # What the turn after `expire!/1` left in the file.
  defp file(dir) do
    login = JSON.decode!(File.read!(Path.join(dir, @file_name)))["claudeAiOauth"] || %{}

    cond do
      login["refreshToken"] in [nil, ""] -> :blank
      login["expiresAt"] == 1 -> :kept
      true -> :renewed
    end
  end

  # Only ever compared, and as a hash, so a failure cannot print the token.
  defp renewal(dir) do
    login = JSON.decode!(File.read!(Path.join(dir, @file_name)))
    :crypto.hash(:sha256, get_in(login, ["claudeAiOauth", "refreshToken"]) || "")
  end
end
