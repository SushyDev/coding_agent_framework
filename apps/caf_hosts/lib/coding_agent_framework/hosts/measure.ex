defmodule CodingAgentFramework.Hosts.Measure do
  @moduledoc """
  What one beat of a pool host reads there and what it makes of it (`docs/design.md`, "Hosts";
  `model/tla/Pool.tla`'s `Measure`; F-368). A pure module: `CodingAgentFramework.Hosts.Beat`
  runs `script/0` over the host's `Shell` connection, `parse/1` reads its output, and
  `judge/2` holds what was read to the pool's bounds.

  One shell run reads everything, with only the shell's builtins, `uname`, `cat` and, on macOS,
  `sysctl`:

    * **Linux**: the cores from `<proc>/cpuinfo`'s `processor` lines, the load from
      `<proc>/loadavg`, the memory and the free memory from `<proc>/meminfo`'s `MemTotal` and
      `MemAvailable`, the pressure from `<proc>/pressure/{cpu,memory}`'s `some avg60`, and
      the room of each cgroup above the shell's own (`<proc>/self/cgroup`, under the cgroup
      root) that caps its memory: `memory.max` less what it uses, `memory.current` without
      `memory.stat`'s `inactive_file` (F-370, F-875);
    * **macOS**: `sysctl -n` of `hw.ncpu`, `hw.memsize`, `vm.loadavg`, `kern.memorystatus_level`
      (the share of memory free, in percent) and `kern.memorystatus_vm_pressure_level` (1
      normal, 2 warn, 4 critical);
    * on both, the flake's revision from `/etc/caf-host/revision` (F-367).

  **Free memory** on Linux is the lesser of `MemAvailable` and each such cgroup's room: the
  `caf` user's slice may cap what its jobs get below what the host has free (F-368's new-2).
  A cgroup's `memory.current` counts the file cache its jobs left behind. The kernel drops the
  inactive part of it when the cgroup nears its cap, as `MemAvailable` assumes for the host, so
  that part is room (F-875). A cgroup whose `memory.stat` cannot be read counts it all as used.

  **Free cores** are the cores less the 1-minute load, rounded down and never below 0. The load,
  not the run queue: on the workstation the run queue read once a second swung from 13 to 68
  within 12 s while the 1-minute load stayed near 29 (`docs/build-notes/F-368.md`), and a beat
  reads once.

  **The veto**, every reason that holds, in this order: `{:revision, read, expected}` (a host
  that runs none of the expected revisions, or tells none; `expected` is the pool's `revision` as
  it was declared, a string or a list), `{:cpu, avg60, bound}` and `{:memory, avg60,
  bound}` (a Linux `some avg60` over its bound), `{:level, level, bound}` (a macOS level at or
  above its bound), and `{:unread, :psi}` or `{:unread, :level}` when the pressure could not be
  read, since a pressure nobody knows is never taken for none.

      iex> alias CodingAgentFramework.Hosts.Measure
      iex> out = "@os\\nLinux\\n@cpuinfo\\n4\\n@loadavg\\n1.50 1.00 0.50 2/300 99\\n" <>
      ...>   "@meminfo\\nMemTotal: 8000 kB\\nMemAvailable: 6000 kB\\n" <>
      ...>   "@cpu\\nsome avg10=0.00 avg60=12.50 avg300=0.00 total=1\\n" <>
      ...>   "@memory\\nsome avg10=0.00 avg60=0.10 avg300=0.00 total=1\\n" <>
      ...>   "@revision\\nabc\\n"
      iex> {:ok, m} = Measure.parse(out)
      iex> {m.os, m.cores, m.free_cores, m.memory, m.free_memory, m.pressure, m.revision}
      {:linux, 4, 2, 8_192_000, 6_144_000, %{cpu: 12.5, memory: 0.1}, "abc"}
      iex> Measure.judge(m, %{revision: "def", cpu: 10.0, memory: 5.0, level: 4})
      [{:revision, "abc", "def"}, {:cpu, 12.5, 10.0}]
      iex> Measure.judge(m, %{revision: ["def", "abc"], cpu: 20.0, memory: 5.0, level: 4})
      []
      iex> Measure.judge(m, %{revision: ["def", "123"], cpu: 20.0, memory: 5.0, level: 4})
      [{:revision, "abc", ["def", "123"]}]
  """

  @type os :: :linux | :darwin
  @type measured :: %{
          os: os,
          cores: pos_integer,
          memory: non_neg_integer,
          load: float,
          free_cores: non_neg_integer,
          free_memory: non_neg_integer,
          pressure: %{cpu: float | nil, memory: float | nil} | %{level: integer | nil},
          revision: String.t() | nil
        }
  @type reason ::
          {:revision, String.t() | nil, String.t() | [String.t(), ...]}
          | {:cpu | :memory, float, number}
          | {:level, integer, integer}
          | {:unread, :psi | :level}

  # $1: the PATH the host's entry names, or empty; $2: the proc directory; $3: the revision file;
  # $4: the cgroup root.
  # Every read's error goes to /dev/null, so a missing file is an empty section, never text.
  @script ~S"""
  [ -n "$1" ] && { PATH=$1; export PATH; }
  P=$2
  os=$(uname -s 2>/dev/null)
  echo "@os"; echo "$os"
  case $os in
  Linux)
    echo "@cpuinfo"
    { n=0; while read -r k _; do [ "$k" = processor ] && n=$((n + 1)); done < "$P/cpuinfo"; echo "$n"; } 2>/dev/null
    echo "@loadavg"; cat "$P/loadavg" 2>/dev/null
    echo "@meminfo"
    {
      while read -r k v _; do
        case $k in MemTotal:|MemAvailable:) echo "$k $v kB" ;; esac
      done < "$P/meminfo"
    } 2>/dev/null
    echo "@cpu"; cat "$P/pressure/cpu" 2>/dev/null
    echo "@memory"; cat "$P/pressure/memory" 2>/dev/null
    echo "@slice"
    {
      read -r g < "$P/self/cgroup" && d=$4${g#0::} &&
        while [ "${#d}" -gt "${#4}" ]; do
          read -r m < "$d/memory.max" && [ "$m" != max ] && read -r c < "$d/memory.current" && {
            f=0
            while read -r k v; do
              [ "$k" != inactive_file ] || { f=$v; break; }
            done < "$d/memory.stat"
            echo "$m $c $f"
          }
          d=${d%/*}
        done
    } 2>/dev/null
    ;;
  Darwin)
    PATH=$PATH:/usr/sbin:/sbin
    for k in hw.ncpu hw.memsize vm.loadavg kern.memorystatus_level kern.memorystatus_vm_pressure_level; do
      echo "@$k"; sysctl -n "$k" 2>/dev/null
    done
    ;;
  esac
  echo "@revision"; cat "$3" 2>/dev/null
  exit 0
  """

  @doc """
  The beat's `/bin/sh` arguments: `path` the `PATH` it runs with (nil for the host's own),
  `proc` the proc directory (`/proc` on a host; a test's own elsewhere), `revision` the
  revision file, `cgroup` the cgroup root (`/sys/fs/cgroup` on a host).

      iex> ["-c", _script, "sh", "", "/proc", "/etc/caf-host/revision", "/sys/fs/cgroup"] =
      ...>   CodingAgentFramework.Hosts.Measure.args(nil, "/proc", "/etc/caf-host/revision")
  """
  @spec args(String.t() | nil, String.t(), String.t(), String.t()) :: [String.t()]
  def args(path, proc, revision, cgroup \\ "/sys/fs/cgroup"),
    do: ["-c", @script, "sh", path || "", proc, revision, cgroup]

  @doc """
  Reads one beat's output: `{:ok, measured}`, or `{:unknown, {:unread, what}}` when the host's
  OS, cores, memory, free memory or load is missing, so nothing is written for it.
  """
  @spec parse(String.t()) :: {:ok, measured} | {:unknown, term}
  def parse(output) do
    s = sections(output)

    case s["os"] do
      "Linux" -> linux(s)
      "Darwin" -> darwin(s)
      other -> {:unknown, {:unread, {:os, other}}}
    end
  end

  defp linux(s) do
    mem = for line <- lines(s["meminfo"]), [k, v | _] = String.split(line), into: %{}, do: {k, v}

    with {:ok, cores} <- need(:cores, pos(int(s["cpuinfo"]))),
         {:ok, load} <- need(:load, float(first(s["loadavg"]))),
         {:ok, memory} <- need(:memory, kib(mem["MemTotal:"])),
         {:ok, free} <- need(:free_memory, kib(mem["MemAvailable:"])) do
      pressure = %{cpu: avg60(s["cpu"]), memory: avg60(s["memory"])}
      free = Enum.min([free | slice(s["slice"])])
      {:ok, measured(:linux, cores, memory, load, free, pressure, s)}
    end
  end

  defp darwin(s) do
    with {:ok, cores} <- need(:cores, pos(int(s["hw.ncpu"]))),
         {:ok, memory} <- need(:memory, int(s["hw.memsize"])),
         {:ok, load} <- need(:load, float(darwin_load(s["vm.loadavg"]))),
         {:ok, level} <- need(:free_memory, int(s["kern.memorystatus_level"])) do
      pressure = %{level: level(int(s["kern.memorystatus_vm_pressure_level"]))}
      {:ok, measured(:darwin, cores, memory, load, div(memory * level, 100), pressure, s)}
    end
  end

  defp measured(os, cores, memory, load, free, pressure, s) do
    %{
      os: os,
      cores: cores,
      memory: memory,
      load: load,
      free_cores: max(0, floor(cores - load)),
      free_memory: free,
      pressure: pressure,
      revision: revision(s["revision"])
    }
  end

  @doc """
  Every veto `measured` meets under `bounds` (`%{revision:, cpu:, memory:, level:}`, as
  `CodingAgentFramework.Hosts.pool/1` fills them), in the module doc's order; `[]` for none.
  """
  @spec judge(measured, map) :: [reason]
  def judge(m, bounds) do
    revision =
      if expected?(m.revision, bounds.revision),
        do: [],
        else: [{:revision, m.revision, bounds.revision}]

    revision ++ pressure(m.os, m.pressure, bounds)
  end

  @doc """
  Whether the revision a host told is one the pool takes: the one, or any of a list (F-956).

      iex> alias CodingAgentFramework.Hosts.Measure
      iex> for read <- ["a", "c", nil], do: Measure.expected?(read, ["a", "b"])
      [true, false, false]
  """
  @spec expected?(String.t() | nil, String.t() | [String.t(), ...]) :: boolean
  def expected?(read, expected), do: read in List.wrap(expected)

  defp pressure(:linux, %{cpu: cpu, memory: memory}, _b) when is_nil(cpu) or is_nil(memory),
    do: [{:unread, :psi}]

  defp pressure(:linux, p, b),
    do: for({k, v} <- [cpu: p.cpu, memory: p.memory], v > b[k], do: {k, v, b[k]})

  defp pressure(:darwin, %{level: nil}, _b), do: [{:unread, :level}]
  defp pressure(:darwin, %{level: n}, b) when n >= b.level, do: [{:level, n, b.level}]
  defp pressure(:darwin, _p, _b), do: []

  # `@name` lines open a section; each section's text is the lines after it.
  defp sections(output) do
    output
    |> String.split("\n")
    |> Enum.reduce({nil, %{}}, fn
      "@" <> name, {_, acc} -> {name, Map.put(acc, name, [])}
      _line, {nil, acc} -> {nil, acc}
      line, {name, acc} -> {name, Map.update!(acc, name, &[line | &1])}
    end)
    |> elem(1)
    |> Map.new(fn {k, v} -> {k, v |> Enum.reverse() |> Enum.join("\n") |> String.trim()} end)
  end

  defp lines(nil), do: []
  defp lines(text), do: String.split(text, "\n", trim: true)

  defp first(nil), do: nil
  defp first(text), do: text |> String.split() |> List.first()

  defp need(what, nil), do: {:unknown, {:unread, what}}
  defp need(_what, v), do: {:ok, v}

  defp pos(0), do: nil
  defp pos(n), do: n

  defp int(nil), do: nil

  defp int(text) do
    case Integer.parse(String.trim(text)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp float(nil), do: nil

  defp float(text) do
    case Float.parse(text) do
      {f, ""} when f >= 0 -> f
      _ -> nil
    end
  end

  defp kib(nil), do: nil
  defp kib(text), do: with(n when is_integer(n) <- int(text), do: n * 1024)

  # `{ 1.20 1.30 1.40 }`
  defp darwin_load(nil), do: nil
  defp darwin_load(text), do: text |> String.trim_leading("{") |> first()

  defp level(n) when n in [1, 2, 4], do: n
  defp level(_), do: nil

  # Each capping cgroup's room, one `max current inactive_file` line each; a line out of shape is
  # left out. The three are read one after another, so the cache may exceed the use read before.
  defp slice(text) do
    for line <- lines(text),
        [m, c, f] <- [String.split(line)],
        [m, c, f] = Enum.map([m, c, f], &int/1),
        nil not in [m, c, f],
        do: max(0, m - max(0, c - f))
  end

  defp avg60(nil), do: nil

  defp avg60(text) do
    with "some " <> fields <- Enum.find(lines(text), &String.starts_with?(&1, "some ")),
         "avg60=" <> v <- Enum.find(String.split(fields), &String.starts_with?(&1, "avg60=")),
         f when is_float(f) <- float(v) do
      f
    else
      _ -> nil
    end
  end

  defp revision(nil), do: nil
  defp revision(""), do: nil
  defp revision(text), do: text |> lines() |> List.first()
end
