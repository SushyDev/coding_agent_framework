defmodule CodingAgentFramework.HostLocaleTest do
  # F-332: what the framework starts on another host runs in the host's UTF-8 locale, whatever
  # locale a non-interactive ssh gives it. The host is this machine reached over a real ssh
  # connection, a test sshd of this test's own (TestSshd), which takes no locale from the client.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Holder, Programs, Shell, TestSshd, Tmux, Tmux.CLI}

  # `wc -m` counts characters in the locale it runs in: one for `ü` in UTF-8, two (its bytes)
  # in `C`.
  @probe ~S(printf '[%s] [%s] ' "$LC_ALL" "$LANG"; printf 'ü' | "$0" -m)

  setup do
    dir = test_dir()
    sshd = TestSshd.start(Path.join(dir, "sshd"))
    paths = Map.drop(programs().paths, [:gh, :ssh, :ssh_keygen])
    {:ok, remote} = Programs.new(sshd.host, paths)
    %{dir: dir, host: sshd.host, programs: remote}
  end

  # What the login itself gives differs by host: an empty `LANG` on one, the system's on another,
  # whose shell startup sets it. The host's locale wins over either (the stand-in of
  # `RemoteHostTest` shows the empty one).
  test "a command over ssh runs in the host's locale, whatever the login sets", c do
    args = ["-c", @probe, program!(:wc)]

    assert {:ok, %{status: 0, output: "[C.UTF-8] [C.UTF-8] 1\n"}} =
             Shell.run(c.host, program!(:sh), args, timeout: scaled(10_000))
  end

  test "a held program on the host runs in its locale, though env -i starts it empty", c do
    {:ok, holder} = Holder.new(c.programs, Path.join(c.dir, "held"), timeout: scaled(5_000))
    File.mkdir_p!(holder.dir)
    out = Path.join(c.dir, "out")
    probe = "{ " <> @probe <> ~S(; } > "$1")

    assert {:ok, _} =
             Holder.hold(holder, "probe", [program!(:sh), "-c", probe, program!(:wc), out])

    assert {:ok, "[C.UTF-8] [C.UTF-8] 1\n"} =
             await(fn ->
               case File.read(out) do
                 {:ok, "[" <> _ = text} ->
                   if text =~ "\n", do: {:ok, text}, else: {:not_yet, text}

                 other ->
                   {:not_yet, other}
               end
             end)
  end

  test "a tmux server on the host runs in its locale, and a pane shows a name whole", c do
    File.write!(Path.join(c.dir, "ünï.txt"), "")
    socket = Path.join(c.dir, "tmux.sock")
    {:ok, server} = CLI.new(c.programs, {:socket, socket}, timeout: scaled(5_000))
    on_exit(fn -> Tmux.kill_server(server) end)

    # In `C`, `ls` writes each byte past ASCII to a terminal as an octal escape; the pane stays.
    ls = Path.join(Path.dirname(program!(:kill)), "ls")
    argv = [program!(:sh), "-c", ~s("$0" "$1"; exec "$2" 60), ls, c.dir, program!(:sleep)]
    assert {:ok, pane} = Tmux.new_session(server, "alpha", argv)

    args = ["-S", socket, "show-environment", "-g"]
    tmux = c.programs.paths.tmux

    assert {:ok, %{status: 0, output: env}} =
             Shell.run(c.host, tmux, args, timeout: scaled(10_000))

    assert "LC_ALL=C.UTF-8" in String.split(env, "\n")
    assert "LANG=C.UTF-8" in String.split(env, "\n")

    assert {:ok, text} =
             await(fn ->
               case Tmux.capture(server, pane, "alpha") do
                 {:ok, %{text: text}} ->
                   if text =~ ".txt", do: {:ok, text}, else: {:not_yet, text}

                 other ->
                   other
               end
             end)

    assert text =~ "ünï.txt"
  end
end
