defmodule CodingAgentFramework.Scheduler.Pressure do
  @moduledoc """
  The host's pressure as three states, `:ok`, `:high` and `:severe`, read from the host's own
  signals and never from the load average (`docs/design.md`, "A lease"). A pure module: the
  `Scheduler` reads a sample on its interval and folds it here.

  **Linux** (`source: :psi`): pressure stall information, `<dir>/{cpu,memory,io}`. Each file's
  `some` line (and `full`, for memory and io) carries a cumulative `total` in microseconds; the
  share of a span stalled is the growth of `total` over the span's length. Any `some` share
  above its threshold (`cpu:`, `memory:`, `io:`) asks for `high`; a memory `full` share above
  `full:` asks for `severe`.

  **Whose stalls** (F-1027). `/proc/pressure/memory` counts every group that thrashes at its own
  limit, so one small container of another program can hold it over the threshold with half of the
  host's memory free. The `Scheduler`'s `files:` names the path of one of the three, `%{memory:
  "/sys/fs/cgroup/user.slice/memory.pressure"}`: the group this host's runs are in, which stalls
  too when the host itself runs out. A file not named is `<dir>`'s.

  **macOS** (`source: {:level, read}`): no stall times; `read` is a function the embedding app
  gives that answers `{:ok, level}`, the kernel's memory-pressure level as an integer. A level
  at or above `level_severe:` asks for `severe`, at or above `level_high:` for `high`. Heavy
  runs there are bounded by a static slot count, the capacity of their resource. The app's
  default `read` runs `sysctl -n kern.memorystatus_vm_pressure_level`, read by `sysctl/1`:
  1 (normal) is `ok`, 2 (warn) `high`, 4 (critical) `severe`; any other value is unknown, never
  `ok`.

  **Hysteresis.** `severe` is taken at once. `high` is taken once each sample of a whole
  `window:` (ms) asked for it. A lower state is taken once no sample of a whole `window:` asked
  for the current state or above, and it is the highest state any of them asked: one quiet
  sample does not admit work again, and samples that flip between `ok` and `high` take
  `severe` down to `high`.

  **The reading.** `reading` holds what set the level: the file and line read, its `share` of
  the span (or the macOS level), the `threshold` it passed and the sample's time `at`, as
  `%{file: :memory, line: :full, share: 0.02, threshold: 0.01, at: ms}`. A `pressure` refusal
  carries it. At `ok` it is nil.

  **The shares** (F-300). `shares` holds every line the last span read, at every level, `ok`
  included: each is a reading with the level it `asks` for once its share passes its
  threshold, in the order they are checked: memory `full` (`severe`), then the `some` lines of
  cpu, memory and io (`high`). On Linux a share is the growth of the line's `total` over the
  span, the number its threshold is held to, not the kernel's own `avg10`. On macOS there are
  no shares, only the kernel's level, held to `level_severe:` and to `level_high:`: two entries
  of `file: :level`. It is nil until a span has been read, since a first sample only starts
  one.

      [%{file: :memory, line: :full, share: 0.0, threshold: 0.01, asks: :severe, at: ms},
       %{file: :cpu, line: :some, share: 0.03, threshold: 0.25, asks: :high, at: ms}, ...]

  **A heavy run's own reading** (F-648). `rest` is the level the lines other than cpu's set,
  under the same hysteresis: a heavy run that waited half its class's `max_wait` is held to it
  (`veto/3`'s `aged:`), so pressure that the landings' own suites make on the CPU does not cut
  it. On macOS the kernel's level has no cpu line, so `rest` is the level.

  **Free memory** (F-648). `free` is the host's `MemAvailable` share of `MemTotal`, read from
  `/proc/meminfo` (`meminfo/1`), so every process on the host counts, every BEAM among them. A
  heavy run waits while it is under `free_min:` (20%), or under `free_landing:` (40%) while a
  landing holds a lease. It is a level, not a rate: the last reading holds, with no window. A
  landing and every other class are never held by it.

  Each threshold is an option with a default. Memory `full`'s, 1% of the span, is measured
  (`docs/build-notes/F-273.md`): on the Linux workstation it grew by under 0.001% of any 2 s
  span at rest and under the test suite, so 1% reads only a real stall. The others are
  placeholders until they are measured.

      iex> alias CodingAgentFramework.Scheduler.Pressure
      iex> p = Pressure.new(window: 1_000)
      iex> p = Pressure.step(p, {:psi, %{cpu: %{some: 0}, memory: %{some: 0, full: 0}, io: %{some: 0, full: 0}}}, 0)
      iex> p = Pressure.step(p, {:psi, %{cpu: %{some: 900_000}, memory: %{some: 0, full: 0}, io: %{some: 0, full: 0}}}, 1_000)
      iex> p.level
      :ok
      iex> for s <- p.shares, do: {s.file, s.line, s.share, s.threshold}
      [{:memory, :full, 0.0, 0.01}, {:cpu, :some, 0.9, 0.25}, {:memory, :some, 0.0, 0.1}, {:io, :some, 0.0, 0.2}]
      iex> p = Pressure.step(p, {:psi, %{cpu: %{some: 1_800_000}, memory: %{some: 0, full: 0}, io: %{some: 0, full: 0}}}, 2_000)
      iex> p.level
      :high
      iex> Pressure.bars?(:high, :heavy)
      true
  """

  @defaults [
    window: 10_000,
    cpu: 0.25,
    memory: 0.10,
    io: 0.20,
    full: 0.01,
    level_high: 2,
    level_severe: 4,
    free_min: 0.20,
    free_landing: 0.40
  ]

  @rank %{ok: 0, high: 1, severe: 2}

  @type level :: :ok | :high | :severe
  @type sample :: {:psi, map} | {:level, integer}
  @type reading :: %{file: atom, line: atom, share: number, threshold: number, at: integer}
  @type share :: %{
          file: atom,
          line: atom,
          share: number,
          threshold: number,
          asks: :high | :severe,
          at: integer
        }
  @type t :: %{
          level: level,
          reading: reading | nil,
          shares: [share] | nil,
          at: integer | nil,
          last: map | nil,
          toward: {level, integer, reading | nil} | nil,
          rest: %{level: level, reading: reading | nil, toward: tuple | nil},
          free: %{share: float, available: integer, total: integer, at: integer} | nil,
          opts: keyword
        }

  @doc "The default thresholds and window (see the module's doc for which are measured)."
  @spec defaults() :: keyword
  def defaults, do: @defaults

  @doc "A fresh state, `:ok`, with the thresholds in `opts` over the defaults."
  @spec new(keyword) :: map
  def new(opts \\ []) do
    %{
      level: :ok,
      reading: nil,
      shares: nil,
      last: nil,
      at: nil,
      toward: nil,
      rest: %{level: :ok, reading: nil, toward: nil},
      free: nil,
      opts: Keyword.merge(@defaults, opts)
    }
  end

  @doc """
  Whether `level` bars a new request of `class`: `severe` bars every class but a person's main
  session, which is always admitted, and a landing, which a memory stall never refuses
  (F-648); `high` bars a heavy run.

      iex> CodingAgentFramework.Scheduler.Pressure.bars?(:severe, :main)
      false
      iex> CodingAgentFramework.Scheduler.Pressure.bars?(:severe, :landing)
      false
  """
  @spec bars?(level, atom) :: boolean
  def bars?(:severe, class), do: class not in [:main, :landing]
  def bars?(:high, class), do: class == :heavy
  def bars?(:ok, _class), do: false

  @doc """
  Folds one sample taken at `now` (ms) into the state. The first sample, and one taken at or
  before the last (a clock set back), only start the next span: a span is never shorter than
  the time between two samples, so no growth is divided by a span it did not happen in.
  """
  @spec step(map, sample, integer) :: map
  def step(%{last: nil} = p, {:psi, sample}, now), do: %{p | last: sample, at: now}

  def step(p, {:psi, sample}, now) when now > p.at do
    o = p.opts
    span = now - p.at

    read = fn file, line, threshold ->
      read(p.last, sample, file, line, span, o[threshold], now)
    end

    checks = [
      {:severe, read.(:memory, :full, :full)},
      {:high, read.(:cpu, :some, :cpu)},
      {:high, read.(:memory, :some, :memory)},
      {:high, read.(:io, :some, :io)}
    ]

    passed? = fn {_, r} -> r.share > r.threshold end
    {asked, reading} = Enum.find(checks, {:ok, nil}, passed?)
    rest = Enum.reject(checks, fn {_, r} -> r.file == :cpu end)
    {rest_asked, rest_reading} = Enum.find(rest, {:ok, nil}, passed?)

    %{p | last: sample, at: now, shares: shares(checks)}
    |> judge(asked, reading, now, o[:window])
    |> Map.put(:rest, judge(p.rest, rest_asked, rest_reading, now, o[:window]))
  end

  def step(p, {:psi, sample}, now), do: %{p | last: sample, at: now}

  def step(p, {:level, n}, now) when is_integer(n) do
    o = p.opts

    held_to = fn threshold ->
      %{file: :level, line: :level, share: n, threshold: o[threshold], at: now}
    end

    checks = [severe: held_to.(:level_severe), high: held_to.(:level_high)]

    {asked, reading} =
      Enum.find(checks, {:ok, nil}, fn {_, r} -> r.share >= r.threshold end)

    # The kernel's level has no cpu line: a heavy run's own reading is the level.
    %{p | shares: shares(checks)}
    |> judge(asked, reading, now, o[:window])
    |> Map.put(:rest, judge(p.rest, asked, reading, now, o[:window]))
  end

  defp shares(checks), do: for({asks, r} <- checks, do: Map.put(r, :asks, asks))

  # Severe at once. Up to `high` once each sample of a whole window asked for it. Down once no
  # sample of a whole window asked for the level or above, to the highest any of them asked:
  # samples that flip between `ok` and `high` take a `severe` level down to `high`. `m` is the
  # state or its `rest`, each with its own level, reading and way toward another.
  defp judge(m, :severe, reading, _now, _window),
    do: %{m | level: :severe, reading: reading, toward: nil}

  defp judge(%{level: level} = m, level, reading, _now, _window),
    do: %{m | reading: reading, toward: nil}

  defp judge(p, asked, reading, now, window) do
    {target, since, kept} =
      case p.toward do
        nil ->
          {asked, now, reading}

        {target, since, kept} ->
          if @rank[asked] >= @rank[target],
            do: {asked, since, reading},
            else: {target, since, kept}
      end

    if now - since >= window,
      do: %{p | level: target, reading: kept, toward: nil},
      else: %{p | toward: {target, since, kept}}
  end

  # One file's line over a span of `span` ms: the share of the span its `total` (µs) grew by,
  # with the threshold it is held to. A line that is missing, or a counter that went back (a
  # reboot), reads 0.
  defp read(last, now_sample, file, line, span, threshold, at) do
    share =
      with %{^line => a} <- Map.get(last, file),
           %{^line => b} <- Map.get(now_sample, file),
           true <- b >= a do
        (b - a) / (span * 1000)
      else
        _ -> 0.0
      end

    %{file: file, line: line, share: share, threshold: threshold, at: at}
  end

  @doc """
  What holds a new request of `class` now, or nil (F-648). Options: `aged:` (a heavy run that
  waited half its class's `max_wait`: held to `rest`, the level of the lines other than cpu's)
  and `landing:` (a landing holds a lease on this host). Answers `{:pressure, level, reading}`
  when the level bars the class, else, for a heavy run, `{:memory, reading}` when free memory
  is under its threshold: `free_min:`, or `free_landing:` beside a landing. The reading names
  the threshold that held it, `%{file: :meminfo, line: :available, share: free, threshold: t,
  landing: boolean, at: ms}`: the 20% one whenever free memory is under it.

      iex> alias CodingAgentFramework.Scheduler.Pressure
      iex> p = Pressure.free(Pressure.new(), %{total: 100, available: 30}, 7)
      iex> Pressure.veto(p, :heavy, aged: false, landing: false)
      nil
      iex> Pressure.veto(p, :heavy, aged: false, landing: true)
      {:memory, %{file: :meminfo, line: :available, share: 0.3, threshold: 0.4, landing: true, at: 7}}
      iex> Pressure.veto(p, :landing, aged: false, landing: true)
      nil
  """
  @spec veto(map, atom, keyword) :: nil | {:pressure, level, reading} | {:memory, map}
  def veto(p, class, opts) do
    landing = Keyword.fetch!(opts, :landing)
    {level, reading} = level_for(p, class, Keyword.fetch!(opts, :aged))

    cond do
      bars?(level, class) -> {:pressure, level, reading}
      class == :heavy -> memory(p, landing)
      true -> nil
    end
  end

  @doc """
  What of the state `p` decides a grant (F-941): the two levels, and the free memory's place
  against its thresholds. `veto/3` bars the same requests by it as by `p`, with no reading in its
  reason. Two samples with equal gates grant alike.

      iex> alias CodingAgentFramework.Scheduler.Pressure
      iex> p = Pressure.new([]) |> Pressure.free(%{total: 100, available: 90}, 1)
      iex> Pressure.gates(p) == Pressure.gates(Pressure.free(p, %{total: 100, available: 80}, 2))
      true
      iex> low = Pressure.free(p, %{total: 1000, available: 1}, 2)
      iex> {:memory, _} = Pressure.veto(low, :heavy, aged: false, landing: false)
      iex> {:memory, _} = Pressure.veto(Pressure.gates(low), :heavy, aged: false, landing: false)
      iex> Pressure.gates(p) == Pressure.gates(low)
      false
  """
  @spec gates(map) :: map
  def gates(%{opts: o} = p) do
    # The share stands for every share between the same thresholds.
    free =
      cond do
        p.free == nil -> nil
        p.free.share < o[:free_min] -> %{share: 0.0, at: nil}
        p.free.share < o[:free_landing] -> %{share: o[:free_min], at: nil}
        true -> nil
      end

    rest = %{level: p.rest.level, reading: nil}
    %{level: p.level, reading: nil, rest: rest, free: free, opts: o}
  end

  # A heavy run aged past half its wait is held to the lines other than cpu's.
  defp level_for(p, :heavy, true), do: {p.rest.level, p.rest.reading}
  defp level_for(p, _class, _aged), do: {p.level, p.reading}

  defp memory(%{free: nil}, _landing), do: nil

  defp memory(%{free: free, opts: o}, landing) do
    threshold =
      cond do
        free.share < o[:free_min] -> o[:free_min]
        landing and free.share < o[:free_landing] -> o[:free_landing]
        true -> nil
      end

    if threshold do
      reading = %{file: :meminfo, line: :available, share: free.share, threshold: threshold}
      {:memory, Map.merge(reading, %{landing: landing, at: free.at})}
    end
  end

  @doc """
  Folds one reading of free memory taken at `now` (ms), `%{total: kb, available: kb}` as
  `meminfo/1` reads it: the last reading holds until the next. A total of 0 changes nothing.
  """
  @spec free(map, %{total: non_neg_integer, available: non_neg_integer}, integer) :: map
  def free(p, %{total: total, available: available}, now) when total > 0 do
    share = Float.round(available / total, 4)
    %{p | free: %{share: share, available: available, total: total, at: now}}
  end

  def free(p, _reading, _now), do: p

  @doc """
  Reads `path` (`/proc/meminfo`) once: `{:ok, %{total: kb, available: kb}}` from `MemTotal`
  and `MemAvailable`, the host's own, so every process on the host counts; or `{:unknown,
  reason}` when it cannot be read or a line is missing.

      iex> CodingAgentFramework.Scheduler.Pressure.parse_meminfo("MemTotal: 8000 kB\\nMemFree: 1 kB\\nMemAvailable: 6000 kB\\n")
      {:ok, %{total: 8000, available: 6000}}
  """
  @spec meminfo(String.t()) :: {:ok, map} | {:unknown, term}
  def meminfo(path \\ "/proc/meminfo") do
    case File.read(path) do
      {:ok, text} -> parse_meminfo(text)
      {:error, reason} -> {:unknown, {:meminfo, reason}}
    end
  end

  @doc "`MemTotal` and `MemAvailable` from a meminfo text, in kB (see `meminfo/1`)."
  @spec parse_meminfo(String.t()) :: {:ok, map} | {:unknown, term}
  def parse_meminfo(text) do
    lines =
      for line <- String.split(text, "\n", trim: true),
          [key, n | _] <- [String.split(line)],
          key in ["MemTotal:", "MemAvailable:"],
          {kb, ""} <- [Integer.parse(n)],
          into: %{},
          do: {key, kb}

    case lines do
      %{"MemTotal:" => total, "MemAvailable:" => available} ->
        {:ok, %{total: total, available: available}}

      _ ->
        {:unknown, {:meminfo, :lines}}
    end
  end

  @doc """
  The macOS kernel's memory-pressure level as `sysctl -n kern.memorystatus_vm_pressure_level`
  prints it (`Shell`'s outcome of that run), as a `{:level, read}` source's `read` answers:
  `{:ok, n}` for 1 (normal), 2 (warn) and 4 (critical), the values the kernel reports there, or `{:unknown, reason}` for any other
  value, output or failure, so a reading nobody knows is never taken for `ok`.

      iex> alias CodingAgentFramework.Scheduler.Pressure
      iex> Pressure.sysctl({:ok, %{status: 0, output: "2\\n"}})
      {:ok, 2}
      iex> Pressure.sysctl({:ok, %{status: 0, output: "3\\n"}})
      {:unknown, {:level, "3"}}
  """
  @spec sysctl(term) :: {:ok, 1 | 2 | 4} | {:unknown, term}
  def sysctl({:ok, %{status: 0, output: out}}) do
    case String.trim(out) do
      n when n in ["1", "2", "4"] -> {:ok, String.to_integer(n)}
      other -> {:unknown, {:level, other}}
    end
  end

  def sysctl(other), do: {:unknown, {:sysctl, other}}

  @doc """
  Reads `<dir>/{cpu,memory,io}` once: `{:ok, {:psi, sample}}`, each file's lines by kind with
  their `total`, or `{:unknown, reason}` when a file cannot be read.
  `files` names another path for a file, such as a cgroup's `memory.pressure` (F-1027).

      iex> CodingAgentFramework.Scheduler.Pressure.parse("some avg10=0.00 avg60=0.00 avg300=0.00 total=42\\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=7\\n")
      %{some: 42, full: 7}
  """
  @spec psi(String.t(), %{optional(atom) => String.t()}) :: {:ok, sample} | {:unknown, term}
  def psi(dir \\ "/proc/pressure", files \\ %{}) do
    Enum.reduce_while([:cpu, :memory, :io], {:ok, %{}}, fn file, {:ok, acc} ->
      case File.read(Map.get(files, file) || Path.join(dir, Atom.to_string(file))) do
        {:ok, text} -> {:cont, {:ok, Map.put(acc, file, parse(text))}}
        {:error, reason} -> {:halt, {:unknown, {:psi, file, reason}}}
      end
    end)
    |> case do
      {:ok, sample} -> {:ok, {:psi, sample}}
      unknown -> unknown
    end
  end

  @doc "A pressure file's lines: `some` and `full`, each with its `total`."
  @spec parse(String.t()) :: %{optional(:some | :full) => non_neg_integer}
  def parse(text) do
    for line <- String.split(text, "\n", trim: true),
        [kind | fields] = String.split(line),
        kind in ["some", "full"],
        "total=" <> n <- fields,
        {total, ""} <- [Integer.parse(n)],
        into: %{},
        do: {String.to_existing_atom(kind), total}
  end
end
