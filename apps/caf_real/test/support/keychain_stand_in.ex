defmodule CodingAgentFramework.KeychainStandIn do
  @moduledoc """
  A program named `security` for sessions whose `HOME` is a test's own folder. On macOS Claude
  Code reads and writes its login by running `security`. With such a `HOME` the real one finds
  no login keychain, and macOS opens a dialog on the person's screen (F-884).

  The stand-in answers every call as the real one answers for a missing item: exit 44, and
  "The specified item could not be found in the keychain." on stderr. `security -i` reads its
  commands from stdin: the stand-in reads stdin to its end and drops it. It passes nothing on.
  It logs each call's subcommand alone in `security.log`, never its arguments or its input,
  which can hold a login.

  It is found by name, through `PATH`. A program that runs `/usr/bin/security` by that path
  does not meet it. So on macOS `guard!/3` lets only a release start that is known to call it by
  name: 2.1.322, read in its program text. 2.1.354 is compiled and holds that path, so it is
  refused there, as every release not in the list is. Run those tests on Linux.

      dir = KeychainStandIn.write!(home)
      release = KeychainStandIn.release(claude)
      KeychainStandIn.guard!(KeychainStandIn.find(dir <> ":/usr/bin"), release)
      #=> :ok
  """

  alias CodingAgentFramework.TestHost

  @marker "# The keychain stand-in of CodingAgentFramework's tests (F-884)."
  # The releases whose program text shows that every call is by name.
  @by_name ~w(2.1.322)
  @subcommands ~w(-i find-generic-password add-generic-password delete-generic-password
                  find-internet-password add-internet-password find-certificate find-identity
                  show-keychain-info unlock-keychain list-keychains default-keychain
                  login-keychain dump-keychain create-keychain dump-trust-settings
                  verify-cert)

  @doc "Writes the stand-in under `home`. Answers its folder, which holds nothing else."
  def write!(home) do
    dir = dir(home)
    path = Path.join(dir, "security")
    File.mkdir_p!(dir)

    File.write!(path, """
    #!/bin/sh
    #{@marker}
    case "$1" in
      #{Enum.join(@subcommands, "|")}) name=$1 ;;
      *) name=other ;;
    esac
    printf '%s\\n' "$name" >> '#{log(home)}'
    [ "$name" != -i ] || '#{TestHost.program!(:cat)}' > /dev/null
    echo "security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain." >&2
    exit 44
    """)

    File.chmod!(path, 0o755)
    dir
  end

  @doc "The folder of the stand-in under `home`."
  def dir(home), do: Path.join(home, "keychain-bin")

  @doc "The log of the stand-in under `home`: one subcommand a line, `other` for an unknown one."
  def log(home), do: Path.join(home, "security.log")

  @doc "The program `security` resolves to along `path` (a `PATH` value), or nil. Runs nothing."
  def find(path) do
    path
    |> String.split(":", trim: true)
    |> Enum.map(&Path.join(&1, "security"))
    |> Enum.find(&executable?/1)
  end

  @doc """
  The release of the Claude Code at `program`, from its Nix store path (the target's, for a
  link), or `:unknown`. It runs nothing, since on macOS the program itself could ask the keychain.

      iex> CodingAgentFramework.KeychainStandIn.release("/nix/store/abc-claude-code-2.1.322/bin/claude")
      "2.1.322"
  """
  def release(program) do
    target =
      case File.read_link(program) do
        {:ok, to} -> Path.expand(to, Path.dirname(program))
        {:error, _} -> program
      end

    case Regex.run(~r{\A/nix/store/[^/]+-claude-code-(\d+\.\d+\.\d+)/}, target) do
      [_, release] -> release
      nil -> :unknown
    end
  end

  @doc """
  Raises on macOS, so that a test starts no session at all, unless `found`, the `security` a
  session would run, is the stand-in, and `release` is known to call it by name. `release` is
  `release/1`'s answer, or `:none` for a program that is no Claude Code, which `found` alone
  settles. `:ok` on any other system, which has no keychain.
  """
  def guard!(found, release, os \\ :os.type())

  def guard!(found, release, {:unix, :darwin}) do
    cond do
      not stand_in?(found) ->
        refuse!("it would run #{found || "no `security`"}, not the tests' stand-in")

      release == :none or release in @by_name ->
        :ok

      release == :unknown ->
        refuse!("the release of its Claude Code cannot be read from its path")

      true ->
        refuse!("Claude Code #{release} is not known to call `security` by name")
    end
  end

  def guard!(_found, _release, _os), do: :ok

  defp refuse!(why) do
    raise "no session started: #{why}, so it could open a Keychain dialog on this Mac. " <>
            "Run this test on Linux."
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp stand_in?(nil), do: false

  defp stand_in?(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, 200)) do
      {:ok, head} when is_binary(head) -> String.contains?(head, @marker)
      _ -> false
    end
  end
end
