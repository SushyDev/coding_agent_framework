defmodule CodingAgentFramework.TestLog do
  @moduledoc """
  A log capture for tests, with the options and the text of `ExUnit.CaptureLog`, that one slow
  line cannot break (F-1042 `new-2`, F-1047).

  ExUnit's one handler formats every line in tasks and waits 5 s for them. When a host is loaded
  and the wait runs out, `:logger` removes that handler, and every capture of every test after it
  is empty. Here each capture adds its own `:logger` handler, under a unique id. The handler's
  callback only checks the level and sends the event to a collector the capture owns. The text is
  formatted once `fun` is over, in the caller, so a slow formatter delays only its own capture.

  The lines of the whole VM are captured, as ExUnit does: a test beside this one that logs is
  heard too. Tell lines apart by metadata (`metadata: [:pid]`), as `TestHost.skips_of/3` does.

  ## What is promised

  A line is in the text when its `Logger` call had returned, in any process of this node, before
  `fun` returned. The callback runs in the logging process and sends before that call returns, and
  the capture asks its collector only after `fun` is over. A line that is still being logged when
  `fun` returns may or may not be in the text; a line logged after is not.

  The handler is removed, and the collector stops, when `fun` returns, when it raises or throws,
  and when the caller dies without running its `after` (the collector monitors the caller).

  ## Options

  `capture_log/2` and `with_log/2` take `ExUnit.CaptureLog`'s options. `:level` keeps the lines at
  that level or above (the default is all). The others go to `Logger.default_formatter/1`:
  `:format`, `:metadata`, `:colors`, and so on, with its defaults.

  ## The default handler

  ExUnit takes the default handler away while its capture is open. This does not: a captured line
  also prints on the terminal when no ExUnit capture (a `@tag :capture_log`) is open at the time.
  F-1047 measured that on `caf_sessions` and `caf_intake` and it printed no more; see its note.
  """

  @type option ::
          {:level, Logger.level() | :all}
          | {:format, term()}
          | {:metadata, :all | [atom()]}
          | {:colors, keyword()}
          | {:formatter, {module(), term()}}

  @doc """
  Runs `fun` and answers the text of the lines logged meanwhile.

      iex> require Logger
      iex> CodingAgentFramework.TestLog.capture_log([format: "$message\\n"], fn -> Logger.error("boom") end)
      "boom\\n"
  """
  @spec capture_log([option()], (-> any())) :: String.t()
  def capture_log(opts \\ [], fun) when is_list(opts) and is_function(fun, 0) do
    {_result, log} = with_log(opts, fun)
    log
  end

  @doc """
  Runs `fun` and answers `{result, text}`, the result of `fun` and the text of the lines logged
  meanwhile.

      iex> require Logger
      iex> opts = [format: "$message\\n"]
      iex> CodingAgentFramework.TestLog.with_log(opts, fn -> Logger.error("boom"); 4 end)
      {4, "boom\\n"}
  """
  @spec with_log([option()], (-> result)) :: {result, String.t()} when result: any()
  def with_log(opts \\ [], fun) when is_list(opts) and is_function(fun, 0) do
    {level, opts} = Keyword.pop(opts, :level)

    {formatter, formatter_config} =
      Keyword.get_lazy(opts, :formatter, fn -> Logger.default_formatter(opts) end)

    collector = start_collector(level || :all)

    try do
      result = fun.()
      {result, format(events(collector), formatter, formatter_config)}
    after
      release(collector)
    end
  end

  # The `:logger` handler callback. It runs in the logging process, so it does nothing but send.
  @doc false
  def log(event, %{config: %{collector: collector, level: level}}) do
    if :logger.compare_levels(event.level, level) in [:gt, :eq],
      do: send(collector, {:event, event})

    :ok
  end

  defp format(events, formatter, config) do
    events |> Enum.map(&formatter.format(&1, config)) |> IO.chardata_to_string()
  end

  # The collector adds its handler and removes it, also when its caller dies, at whatever step, so a
  # killed test leaves nothing behind.
  defp start_collector(level) do
    caller = self()

    {collector, ref} =
      spawn_monitor(fn ->
        caller_ref = Process.monitor(caller)
        id = :"caf_test_log_#{System.unique_integer([:positive])}"
        config = %{collector: self(), level: level}
        :ok = in_turn(fn -> add(id, config, 100) end)
        send(caller, {:open, self()})
        collect(caller_ref, [])
        in_turn(fn -> :logger.remove_handler(id) end)
      end)

    receive do
      {:open, ^collector} ->
        Process.demonitor(ref, [:flush])
        collector

      {:DOWN, ^ref, _, _, reason} ->
        exit({:log_collector_down, reason})
    end
  end

  defp collect(caller_ref, events) do
    receive do
      {:event, event} ->
        collect(caller_ref, [event | events])

      {:take, from, ref} ->
        send(from, {ref, Enum.reverse(events)})
        collect(caller_ref, [])

      :stop ->
        :ok

      {:DOWN, ^caller_ref, _, _, _} ->
        :ok
    end
  end

  # `:logger` computes the list of handlers when a removal is asked for and writes it later, so what
  # was added or removed in between is undone. Captures therefore take turns. ExUnit's handlers take
  # none. A removal of theirs that can undo this add was asked for before the add returned, and an
  # update of the config waits behind it. So after the update the list is as it stays, and a handler
  # that left it is added again.
  defp add(id, _config, 0), do: exit({:handler_lost, id})

  defp add(id, config, tries) do
    :ok = :logger.add_handler(id, __MODULE__, %{config: config})
    :ok = :logger.update_handler_config(id, :filter_default, :log)

    if id in :logger.get_handler_ids() do
      :ok
    else
      :ok = :logger.remove_handler(id)
      add(id, config, tries - 1)
    end
  end

  # Runs `fun` in a process of its own that holds the turn by its name, so a turn ends with its
  # process, however that ends. The name is the VM's, as `:logger` is.
  defp in_turn(fun) do
    {pid, ref} =
      spawn_monitor(fn ->
        take_turn()
        exit({:turn, fun.()})
      end)

    receive do
      {:DOWN, ^ref, _, ^pid, {:turn, result}} -> result
      {:DOWN, ^ref, _, ^pid, reason} -> exit(reason)
    end
  end

  defp take_turn do
    Process.register(self(), __MODULE__)
  rescue
    ArgumentError ->
      ref = Process.monitor(__MODULE__)
      receive do: ({:DOWN, ^ref, _, _, _} -> take_turn())
  end

  # Asked once `fun` is over, and answered at once, or never if the collector is gone: the
  # monitor ends the wait either way.
  defp events(collector) do
    ref = Process.monitor(collector)
    send(collector, {:take, self(), ref})

    receive do
      {^ref, events} ->
        Process.demonitor(ref, [:flush])
        events

      {:DOWN, ^ref, _, _, reason} ->
        exit({:log_collector_down, reason})
    end
  end

  # Returns once the handler is removed.
  defp release(collector) do
    ref = Process.monitor(collector)
    send(collector, :stop)
    receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
  end
end
