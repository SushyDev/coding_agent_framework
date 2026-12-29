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

    id = :"caf_test_log_#{System.unique_integer([:positive])}"
    collector = start_collector(id)

    :ok =
      :logger.add_handler(id, __MODULE__, %{config: %{collector: collector, level: level || :all}})

    try do
      result = fun.()
      {result, format(events(collector), formatter, formatter_config)}
    after
      release(id, collector)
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

  # The collector removes the handler itself when its caller dies, so that a killed test leaves
  # nothing behind.
  defp start_collector(id) do
    caller = self()

    spawn(fn ->
      caller_ref = Process.monitor(caller)
      collect(id, caller_ref, [])
    end)
  end

  defp collect(id, caller_ref, events) do
    receive do
      {:event, event} ->
        collect(id, caller_ref, [event | events])

      {:take, from, ref} ->
        send(from, {ref, Enum.reverse(events)})
        collect(id, caller_ref, [])

      :stop ->
        remove(id)

      {:DOWN, ^caller_ref, _, _, _} ->
        remove(id)
    end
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

  defp release(id, collector) do
    remove(id)
    send(collector, :stop)
    :ok
  end

  defp remove(id) do
    _ = :logger.remove_handler(id)
    :ok
  end
end
