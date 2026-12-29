defmodule CodingAgentFramework.Copies.EndsTest do
  # F-1038: a send cut at its bound says what both its ends were doing. The host is this machine
  # behind a real sshd of the test's own, so each end has a process group of its own there. Its
  # rsync is a stand-in that hangs once it serves a send, and its ssh one that hangs a look.
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Copies.Ends

  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.{Copies, Host, Programs, TestSshd}
  alias CodingAgentFramework.Copies.Ends
  @subject_told_timeout 100

  defp script(dir, name, text) do
    path = Path.join(dir, name)
    File.write!(path, "#!#{program!(:sh)}\n" <> text)
    File.chmod!(path, 0o755)
    path
  end

  defp hanging_hosts do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    env = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    git = fn args -> {_, 0} = System.cmd(program!(:git), ["-C", wt | args], env: env) end
    for path <- [wt, Path.join(dir, "pids"), Path.join(dir, "bin")], do: File.mkdir_p!(path)
    git.(["init", "-q"])
    File.write!(Path.join(wt, "a.txt"), "one\n")
    git.(["add", "."])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "first"])
    # Content git does not have yet, so there is a file to send.
    File.write!(Path.join(wt, "a.txt"), "two\n")

    # The server's short options have an `n` for the comparison only.
    rsync =
      script(Path.join(dir, "bin"), "rsync", """
      case $2 in *n*) exec #{program!(:rsync)} "$@" ;; esac
      : 2>/dev/null > "#{dir}/pids/$$" || exit 0
      i=0
      while [ $i -lt #{stand_in_idle()} ] && #{program!(:sleep)} 1; do i=$((i + 1)); done
      """)

    ssh =
      script(dir, "ssh", """
      case "$*" in
        */at-start/*0.05*|*caf-ends*/at-mute.lock*) exec #{program!(:sleep)} #{stand_in_idle()} ;;
      esac
      exec #{program!(:ssh)} "$@"
      """)

    host = TestSshd.start(Path.join(dir, "sshd")).host
    {:ssh, _ssh, dest} = host.reach
    host = Host.ssh("box", ssh, dest, program!(:kill), options: host.options)
    {:ok, remote} = Programs.new(host, %{programs().paths | rsync: rsync})
    copies = start_supervised!({Copies, dir: Path.join(dir, "local"), programs: programs()})
    box = %{programs: remote, dir: Path.join(dir, "box"), project: "p", tree: "p"}
    %{dir: dir, wt: wt, copies: copies, copy: &Map.put(box, :name, &1), dest: dest}
  end

  @tag timeout: test_timeout()
  test "a send cut at its bound says what both ends were doing, and a look never holds it" do
    c = hanging_hosts()
    # Over twice the look's time once the steps before the send took theirs.
    bound = scaled(8_000)

    cut = fn name ->
      copy = c.copy.(name)
      {:ok, :taken} = Copies.take(c.copies, copy, "r1")
      opts = [timeout: bound, lock_wait: bound, look: scaled(3_000)]
      {us, answer} = :timer.tc(fn -> Copies.sync(c.copies, copy, "r1", c.wt, opts) end)

      assert {:refused, {:sync, {:timeout, %{step: :send, ms: ms, took: took, ends: ends}}}} =
               answer

      assert Enum.sum(Keyword.values(took)) + ms <= bound
      assert div(us, 1_000) < bound + scaled(3_000)
      for text <- Map.values(ends), part <- ["/", c.dest, "caf-"], do: refute(text =~ part)
      {name, ends}
    end

    {ends, log} =
      with_log([level: :info], fn ->
        ~w(at-hang at-start at-mute)
        |> Enum.map(&Task.async(fn -> cut.(&1) end))
        |> Task.await_many(scaled(40_000))
        |> Map.new()
      end)

    # The transfer hangs in the host's rsync, under the lock. macOS names a script by its shell.
    assert %{here: here, host: host} = ends["at-hang"]
    assert here =~ ~r/\Aload [\d.]+: rsync \S \d+s \S+ r(\d+|-) w(\d+|-), .*ssh \S \d+s /
    assert host =~ ~r/\Aload [\d.]+: .*flock \S \d+s .*, (rsync|sh) \S \d+s /
    refute host =~ "ssh "
    assert log =~ "; here #{here}; host #{host})"

    # The host's script never began, and a look at the host that hangs itself.
    assert %{here: "load " <> _, host: host} = ends["at-start"]
    assert host =~ ~r/\Aload [\d.]+: not_begun\z/
    assert %{here: "load " <> _, host: "no_answer"} = ends["at-mute"]
  end

  test "a look that ends or hangs without a text reads no_answer, and leaves the answer as it is" do
    me = self()

    looks = %{
      here: fn 7, _opts -> exit(send(me, :here)) end,
      host: fn 7, _opts ->
        send(me, :host)
        receive(do: (:never -> "text"))
      end
    }

    for answer <- [{:cut, {:timeout, 9}}, {:cut, {:status, 12, "broken"}}, {:ok, "sent"}] do
      send = fn opts ->
        opts[:started].(7)
        assert_receive :here, scaled(5_000)
        assert_receive :host, scaled(5_000)
        answer
      end

      told = Ends.told([timeout: @subject_told_timeout, look: 50], looks, send)

      if answer == {:cut, {:timeout, 9}},
        do:
          assert(
            told == {:cut, {:timeout, %{ms: 9, ends: %{here: "no_answer", host: "no_answer"}}}}
          ),
        else: assert(told == answer)
    end
  end

  test "a send under twice the look's time gets none" do
    looks = %{here: fn _, _ -> flunk("looked") end}
    send = fn opts -> {:cut, {:timeout, opts[:started] || opts[:timeout]}} end
    assert Ends.told([timeout: 99, look: 50], looks, send) == {:cut, {:timeout, 99}}
  end
end
