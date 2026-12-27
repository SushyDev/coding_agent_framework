defmodule CodingAgentFramework.RegistryStartTest do
  @moduledoc """
  The programs one read starts, and the starts a `Registry` keeps between reads (F-898,
  `model/tla/RegistryStart.tla`). A directory of the test's own stands for `/proc`. A stand-in
  sh and a stand-in ps write one line each time they start, so each count is of real starts.
  """
  use ExUnit.Case, async: true

  alias CodingAgentFramework.{Registry, TestHost}

  @old "Tue Nov 24 09:00:00 2026"
  @new "Tue Nov 24 09:00:07 2026"
  @pids 1001..1048

  setup do
    dir = TestHost.test_dir()
    for d <- ~w(sessions proc), do: File.mkdir_p!(Path.join(dir, d))
    [sh, mv] = Enum.map([:sh, :mv], &real/1)

    # It prints the form in `form` for each pid of its last argument. With `fail` it fails; with
    # `step` it steps the clock before it prints.
    program(dir, "ps", """
    #!#{sh}
    d='#{dir}'; echo >> "$d/ps-starts"
    [ -e "$d/fail" ] && { echo 'ps: cannot read' >&2; exit 1; }
    if [ -e "$d/step" ]; then
      #{mv} "$d/step" "$d/stepped"; printf 'btime 2\\n' > "$d/proc/stat"; echo '#{@new}' > "$d/form"
    fi
    IFS= read -r form < "$d/form"
    for l; do :; done
    IFS=,
    for p in $l; do printf '  %s %s\\n' "$p" "$form"; done
    """)

    program(dir, "sh", "#!#{sh}\necho >> '#{dir}/sh-starts'\nexec #{sh} \"$@\"\n")
    clock(dir, 1, @old)
    {:ok, dir: dir}
  end

  defp real(name) do
    path = System.find_executable("#{name}")
    path || flunk("no #{name} on this host")
  end

  defp program(dir, name, text) do
    path = Path.join(dir, name)
    File.write!(path, text)
    File.chmod!(path, 0o755)
  end

  # The host's boot time, and the form `ps` prints at it.
  defp clock(dir, btime, form) do
    File.write!(
      Path.join(dir, "proc/stat"),
      "cpu  1 2 3\nintr 5 6\nbtime #{btime}\nprocesses 9\n"
    )

    File.write!(Path.join(dir, "form"), form <> "\n")
  end

  # A process of the stand-in `/proc`; its name holds spaces and parentheses.
  defp process(dir, pid, ticks) do
    File.mkdir_p!(Path.join([dir, "proc", "#{pid}"]))

    line = "#{pid} (a) (b c)) S 1 1 1 0 -1 0 7 0 0 0 3 1 0 0 20 0 9 0 #{ticks} 8 9\n"
    File.write!(stat(dir, pid), line)
  end

  defp stat(dir, pid), do: Path.join([dir, "proc", "#{pid}", "stat"])
  defp session(dir, pid), do: Path.join([dir, "sessions", "#{pid}.json"])

  defp put(dir, pid, start) do
    file = %{pid: pid, sessionId: "s#{pid}", procStart: start, status: "idle"}
    File.write!(session(dir, pid), JSON.encode!(file))
  end

  defp live(dir, pids) do
    for pid <- pids do
      process(dir, pid, "#{pid}77")
      put(dir, pid, "#{pid}77")
    end
  end

  defp start(dir) do
    programs =
      TestHost.programs(TestHost.host(), %{sh: Path.join(dir, "sh"), ps: Path.join(dir, "ps")})

    start_supervised!(
      {Registry,
       programs: programs,
       accounts: %{"a" => dir},
       db: Path.join(dir, "registry.db"),
       proc: Path.join(dir, "proc")},
      id: make_ref()
    )
  end

  # One read: the shells and the ps it started, and each pid's `{alive, proc_start}`.
  defp read(reg, dir) do
    for name <- ~w(sh ps), do: File.rm(Path.join(dir, name <> "-starts"))
    assert {:ok, _} = Registry.read(reg)

    [sh, ps] =
      for name <- ~w(sh ps) do
        case File.read(Path.join(dir, name <> "-starts")) do
          {:ok, lines} -> byte_size(lines)
          {:error, :enoent} -> 0
        end
      end

    {:ok, %{rows: rows}} = Registry.rows(reg, "a")
    {{sh, ps}, Map.new(rows, &{&1.pid, {&1.alive, &1.proc_start}})}
  end

  defp all(pids, judged), do: Map.new(pids, &{&1, judged})

  test "48 sessions: one shell while nothing moved, and two more programs for a new one",
       %{dir: dir} do
    live(dir, @pids)
    reg = start(dir)
    known = all(@pids, {:live, @old})

    # The first read after a start converts them all with one ps.
    assert read(reg, dir) == {{2, 1}, known}
    assert read(reg, dir) == {{1, 0}, known}

    live(dir, [2000])
    known = Map.put(known, 2000, {:live, @old})
    assert read(reg, dir) == {{2, 1}, known}
    assert read(reg, dir) == {{1, 0}, known}

    # A restart trusts nothing kept, whatever its table holds.
    again = start(dir)
    assert read(again, dir) == {{2, 1}, known}
    assert read(again, dir) == {{1, 0}, known}
  end

  # Break "TrustKept": each of these pairs is kept when its process changes.
  test "a kept pair whose process ended, was replaced or cannot be read starts no ps",
       %{dir: dir} do
    live(dir, @pids)
    reg = start(dir)
    known = all(@pids, {:live, @old})
    assert {{2, 1}, ^known} = read(reg, dir)

    File.rm_rf!(Path.join([dir, "proc", "1001"]))
    process(dir, 1002, "9999999")
    File.chmod!(stat(dir, 1003), 0o000)

    changed =
      Map.merge(known, %{1001 => {:gone, nil}, 1002 => {:replaced, nil}, 1003 => {:unknown, nil}})

    assert read(reg, dir) == {{1, 0}, changed}

    # Read again, the pair is the same one: its file named it all along.
    File.chmod!(stat(dir, 1003), 0o644)
    assert read(reg, dir) == {{1, 0}, %{changed | 1003 => {:live, @old}}}

    # A session that ended takes its file with it.
    File.rm!(session(dir, 1004))
    assert {{1, 0}, rows} = read(reg, dir)
    refute is_map_key(rows, 1004)
  end

  # Break "KeepAcrossStep".
  test "a clock step costs one ps, and every row takes the new form", %{dir: dir} do
    live(dir, @pids)
    reg = start(dir)
    assert {{2, 1}, _} = read(reg, dir)

    clock(dir, 2, @new)
    assert read(reg, dir) == {{2, 1}, all(@pids, {:live, @new})}
    assert read(reg, dir) == {{1, 0}, all(@pids, {:live, @new})}
  end

  # Breaks "MixForms" and "BootOnce": the step comes after the read took the old boot time.
  test "a clock step while a new session's ps runs mixes no forms and keeps none", %{dir: dir} do
    live(dir, @pids)
    reg = start(dir)
    assert {{2, 1}, _} = read(reg, dir)

    live(dir, [2000])
    File.touch!(Path.join(dir, "step"))
    rows = all([2000 | Enum.to_list(@pids)], {:live, @new})
    assert read(reg, dir) == {{2, 1}, rows}
    assert read(reg, dir) == {{2, 1}, rows}
    assert read(reg, dir) == {{1, 0}, rows}
  end

  test "a boot time that cannot be read keeps nothing and uses nothing kept", %{dir: dir} do
    live(dir, @pids)
    reg = start(dir)
    assert {{2, 1}, _} = read(reg, dir)

    File.write!(Path.join(dir, "form"), @new <> "\n")
    File.chmod!(Path.join(dir, "proc/stat"), 0o000)
    assert read(reg, dir) == {{2, 1}, all(@pids, {:live, @new})}
    assert read(reg, dir) == {{2, 1}, all(@pids, {:live, @new})}
  end

  test "a ps that fails for a new session makes every live one unknown for that read",
       %{dir: dir} do
    live(dir, @pids)
    process(dir, 1001, "9999999")
    reg = start(dir)
    assert {{2, 1}, known} = read(reg, dir)

    live(dir, [2000])
    File.touch!(Path.join(dir, "fail"))
    unknown = all([2000 | Enum.to_list(1002..1048)], {:unknown, nil})
    assert read(reg, dir) == {{2, 1}, Map.put(unknown, 1001, {:replaced, nil})}

    File.rm!(Path.join(dir, "fail"))
    assert read(reg, dir) == {{2, 1}, Map.put(known, 2000, {:live, @old})}
  end

  # Break "KeepGone": a pair whose file left is a new one when the file comes back.
  test "a pair leaves with its session file", %{dir: dir} do
    live(dir, @pids)
    reg = start(dir)
    assert {{2, 1}, known} = read(reg, dir)

    File.rm!(session(dir, 1001))
    assert {{1, 0}, _} = read(reg, dir)
    assert map_size(TestHost.state_of(reg).kept.forms) == 47

    put(dir, 1001, "100177")
    assert read(reg, dir) == {{2, 1}, known}
  end

  # The row keeps its last good start, in the `ps` form, which only a ps can check.
  test "a half-written session file costs one ps a read while it stays so", %{dir: dir} do
    live(dir, @pids)
    reg = start(dir)
    assert {{2, 1}, known} = read(reg, dir)

    File.write!(session(dir, 1001), ~s({"pid": 1001, "sess))
    assert read(reg, dir) == {{1, 1}, known}
    assert read(reg, dir) == {{1, 1}, known}

    put(dir, 1001, "100177")
    assert read(reg, dir) == {{2, 1}, known}
    assert read(reg, dir) == {{1, 0}, known}
  end

  # macOS: every start is in the `ps` form, and there is no `/proc`.
  test "with no /proc and starts in the ps form, each read is one shell and one ps",
       %{dir: dir} do
    File.rm_rf!(Path.join(dir, "proc"))
    for pid <- @pids, do: put(dir, pid, @old)
    reg = start(dir)
    assert read(reg, dir) == {{1, 1}, all(@pids, {:live, @old})}
    assert read(reg, dir) == {{1, 1}, all(@pids, {:live, @old})}
  end
end
