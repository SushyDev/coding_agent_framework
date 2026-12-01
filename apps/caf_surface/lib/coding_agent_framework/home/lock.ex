defmodule CodingAgentFramework.Home.Lock do
  @moduledoc """
  A home belongs to one tree at a time (F-215, `model/tla/HomeLock.tla`). Two trees on one home
  would share its `caf.db`, its tmux and dtach sockets, its leases and its tool home, so a tree
  takes the home before it opens anything in it and holds it for its whole life. This is the
  process that holds it: one per tree, with no name but the instance's own, started by
  `CodingAgentFramework.start_link/1`. With its keeper (below) it is the tree's first two
  children, so the two stop last.

  **The lock** is SQLite's write lock on `<home>/home.lock`, an empty file of its own, taken by
  an immediate transaction that is never committed (`CodingAgentFramework.Store.hold/1`).
  SQLite takes that lock from the operating system, so it is one try, which gets the lock or is
  refused at once, between two takers in one VM as between two VMs on one host.

  **When the home is free again.**

    * After a normal stop or a `release/1`: once the holder has ended.
    * After a death in a VM that lives on, whichever of the tree's processes is killed: once the
      tree has ended, and once the holder and its keeper have both ended. A start made right
      after either is not refused `home_held` for this tree (F-423, `model/tla/HomeLock.tla`).
    * After the VM's death: when the operating system has closed the VM's files, which it does
      as the VM ends. A death leaves nothing a person must clear. The file stays, and holds
      nothing.

  **The keeper.** A connection that no process refers to is closed when it is collected, at a
  moment after its process's end is announced (`Store.hold/1`), so a holder killed outright
  would give the home back late. The holder therefore shares its one connection with a keeper,
  a second process that does nothing else. Each traps exits and closes the connection when the
  other ends, so the one left closes it before its own end. The keeper is the tree's first
  child, before the holder: the tree stops it last and ends only after it, so the home is given
  back after every other part has stopped and before the tree's end. A start of the same name
  waits for both (`whereis/1`).

  **The holder's record.** Right after its take, the holder writes `<home>/home.holder`: its
  instance, its VM's OS pid, its node and when it took the home, one `key value` per line. A
  refused start reads it into `{:refused, {:home_held, holder}}`, a map of those four keys, or
  `:unknown` when there is none to read. The record is written after the take, so a refusal in
  that instant names the one before it, if any. A normal stop removes it; a death leaves it,
  and the next holder writes over it.

      {:ok, lock} = CodingAgentFramework.Home.Lock.take(config)
      {:refused, {:home_held, %{instance: "a", os_pid: "4242", node: "nonode@nohost",
                                taken_at: 1_795_400_000_000}}} =
        CodingAgentFramework.Home.Lock.take(other_config_on_the_same_home)
  """

  use GenServer

  alias CodingAgentFramework.{Config, Store}

  @call 5_000
  @prefix "Elixir.CodingAgentFramework.Home.Lock."
  # Not a prefix of the holder's, nor it of this, so no instance's name gives the other's.
  @keeper "caf home keeper "

  @doc """
  Takes the home `config` names, for the calling process: starts the holder, which makes the
  home's directory, takes the lock and writes its record. Answers `{:ok, pid}`; `{:refused,
  {:home_held, holder}}` when another tree holds the home, having written nothing;
  `{:refused, {:instance_running, name}}` when a holder of this instance's name still runs in
  this VM; `{:refused, {:sqlite, reason}}` when the lock's file cannot be opened or locked; or
  `{:unknown, reason}` when the directory or the record cannot be written, or the holder did
  not answer (its lock is given back as it ends).

  Until a tree adopts it (`adopt/1`), the holder ends with the calling process.
  """
  @spec take(Config.t()) :: {:ok, pid} | {:refused, term} | {:unknown, term}
  def take(%Config{} = c) do
    case GenServer.start(__MODULE__, {c, self()}, name: name(c.instance), timeout: @call) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:shutdown, {:refused, _} = refused}} -> refused
      {:error, {:shutdown, {:unknown, _} = unknown}} -> unknown
      {:error, {:already_started, _}} -> {:refused, {:instance_running, c.instance}}
      {:error, reason} -> {:unknown, {:home_lock, reason}}
    end
  end

  @doc false
  # The tree's child start for the holder: run in the tree's supervisor, which the holder then
  # ends with. The holder is already running, so a restart of this child finds it gone.
  def adopt(lock) do
    GenServer.call(lock, {:adopt, self()}, @call)
    {:ok, lock}
  catch
    :exit, _ -> {:error, :home_lost}
  end

  @doc false
  # The tree's child start for the keeper, before the holder's: the keeper links to the tree and
  # from then on ends only with it, so the tree's end comes after the connection's close.
  def adopt_keeper(lock) do
    keeper = GenServer.call(lock, :keeper, @call)
    watch = Process.monitor(keeper)
    send(keeper, {:adopt, self(), watch})

    receive do
      {^watch, :adopted} ->
        Process.demonitor(watch, [:flush])
        {:ok, keeper}

      {:DOWN, ^watch, :process, _, _} ->
        {:error, :home_lost}
    after
      @call ->
        Process.demonitor(watch, [:flush])
        {:error, :home_lost}
    end
  catch
    :exit, _ -> {:error, :home_lost}
  end

  @doc """
  Gives the home back: stops the holder, which removes its record and closes the lock's file,
  and so its keeper. For a start that took the home and then did not start its tree. Answers
  `:ok`, also for a holder already ended.
  """
  @spec release(pid) :: :ok
  def release(lock) do
    GenServer.stop(lock, :normal, @call)
  catch
    :exit, _ -> :ok
  end

  @doc """
  The holder and the keeper of the instance named `instance` in this VM, those still running:
  what a start of the same name waits for, as it waits for the instance's `Registry`. Once both
  have ended, the home they held is free.

      [] = CodingAgentFramework.Home.Lock.whereis("no-such-instance")
  """
  @spec whereis(String.t()) :: [pid]
  def whereis(instance) do
    for prefix <- [@prefix, @keeper],
        pid = registered(prefix <> instance),
        is_pid(pid),
        do: pid
  end

  defp registered(name) do
    Process.whereis(String.to_existing_atom(name))
  rescue
    ArgumentError -> nil
  end

  defp name(instance), do: String.to_atom(@prefix <> instance)

  @impl true
  def init({c, starter}) do
    # The tree's exit reaches the holder as a message, so it closes the file before it ends.
    Process.flag(:trap_exit, true)
    lock = Config.path(c, "home.lock")
    record = Config.path(c, "home.holder")

    with :ok <- dir(c.home),
         {:ok, keeper} <- keeper(c.instance),
         {:ok, db} <- take(lock, record),
         :ok <- share(keeper, db),
         :ok <- write_record(c, record, db) do
      {:ok, %{db: db, record: record, starter: Process.monitor(starter), keeper: keeper}}
    else
      outcome -> {:stop, {:shutdown, outcome}}
    end
  end

  # Starts the keeper, linked to this holder and trapping exits before it answers, so no end of
  # this holder from then on goes past it.
  defp keeper(instance) do
    holder = self()
    keeper = spawn(fn -> keep(holder) end)

    try do
      Process.register(keeper, String.to_atom(@keeper <> instance))
    rescue
      # An old keeper of this name still closing its connection.
      ArgumentError ->
        Process.exit(keeper, :kill)
        {:refused, {:instance_running, instance}}
    else
      true ->
        receive do
          {:keeping, ^keeper} -> {:ok, keeper}
        after
          @call -> {:unknown, {:home_lock, :keeper}}
        end
    end
  end

  # Sent before anything else can end this holder, and ahead of the exit signal of any end it
  # meets later, so from here the keeper refers to the connection too.
  defp share(keeper, db) do
    send(keeper, {:db, db})
    :ok
  end

  # The keeper: it holds the holder's connection and nothing else. Until a tree adopts it, it
  # ends with the holder; once adopted, with the tree only, which stops it after every other
  # part. Either way it closes the connection before it ends.
  defp keep(holder) do
    Process.flag(:trap_exit, true)
    Process.link(holder)
    send(holder, {:keeping, self()})
    keeping(holder, nil, nil)
  end

  defp keeping(holder, db, tree) do
    receive do
      {:db, db} ->
        keeping(holder, db, tree)

      {:adopt, from, ref} ->
        Process.link(from)
        send(from, {ref, :adopted})
        keeping(holder, db, from)

      {:EXIT, from, reason} when from == tree or (from == holder and tree == nil) ->
        if db, do: Store.let_go(db)
        exit(reason)

      _other ->
        keeping(holder, db, tree)
    end
  end

  defp dir(home) do
    case File.mkdir_p(home) do
      :ok -> :ok
      {:error, reason} -> {:unknown, {home, reason}}
    end
  end

  defp take(lock, record) do
    case Store.hold(lock) do
      {:ok, db} -> {:ok, db}
      {:refused, :held} -> {:refused, {:home_held, holder(record)}}
      {:refused, _} = refused -> refused
    end
  end

  defp write_record(c, record, db) do
    fields = [
      instance: c.instance,
      os_pid: System.pid(),
      node: Atom.to_string(node()),
      taken_at: System.os_time(:millisecond)
    ]

    text = Enum.map_join(fields, fn {k, v} -> "#{k} #{v}\n" end)
    # Written whole, then renamed into place, so a reader never reads half of it.
    new = "#{record}.#{System.pid()}.new"

    with :ok <- File.write(new, text),
         :ok <- File.rename(new, record) do
      :ok
    else
      {:error, reason} ->
        Store.let_go(db)
        {:unknown, {record, reason}}
    end
  end

  # The record as the holder wrote it, or :unknown.
  defp holder(record) do
    with {:ok, text} <- File.read(record),
         %{instance: _, os_pid: _, node: _, taken_at: at} = fields <- parse(text),
         {at, ""} <- Integer.parse(at) do
      %{fields | taken_at: at}
    else
      _ -> :unknown
    end
  end

  defp parse(text) do
    for line <- String.split(text, "\n", trim: true),
        [key, value] <- [String.split(line, " ", parts: 2)],
        key in ~w(instance os_pid node taken_at),
        into: %{},
        do: {String.to_existing_atom(key), value}
  end

  @impl true
  def handle_call({:adopt, tree}, _from, s) do
    Process.demonitor(s.starter, [:flush])
    Process.link(tree)
    {:reply, :ok, %{s | starter: nil}}
  end

  def handle_call(:keeper, _from, s), do: {:reply, s.keeper, s}

  @impl true
  # The start that took the home ended before a tree adopted it.
  def handle_info({:DOWN, ref, :process, _, _}, %{starter: ref} = s), do: {:stop, :normal, s}
  # The tree ended (its shutdown, or its death), or the keeper did.
  def handle_info({:EXIT, _tree, _reason}, s), do: {:stop, :shutdown, s}
  def handle_info(_other, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    # The record first, while the home is still held, so it never names a later holder.
    File.rm(s.record)
    Store.let_go(s.db)
  end
end
