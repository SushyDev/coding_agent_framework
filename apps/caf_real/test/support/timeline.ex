defmodule CodingAgentFramework.Timeline do
  @moduledoc """
  What a Claude Code session posts and writes, in one order, for the CLI tier's recordings
  (F-884): each hook's input as it comes, each line of a headless session's stdout, and the
  notes a test adds. Each entry is `%{ms:, from:, what:, data:}`, `ms` since the start.

  `hooks/2` is the settings' `hooks` that post every event here. `SessionStart` runs no `http`
  hook (F-236), so a `command` hook posts it with curl; every other event is an `http` hook, as
  the framework's own are, so an event that is not here was not posted over `http`.

      timeline = start_supervised!(Timeline)
      url = Timeline.listen!(timeline)
      File.write!(settings, JSON.encode!(%{hooks: Timeline.hooks(url)}))
  """
  use Agent

  alias CodingAgentFramework.TestHost

  @http ~w(PreCompact PostCompact UserPromptSubmit Stop StopFailure SubagentStart SubagentStop
           Notification SessionEnd)

  defmodule Listener do
    @moduledoc "The listener `Timeline.listen!/1` starts: each post becomes an entry."
    @behaviour Plug

    import Plug.Conn

    @impl true
    def init(timeline), do: timeline

    @impl true
    def call(conn, timeline) do
      {:ok, body, conn} = read_body(conn)
      input = JSON.decode!(body)
      from = if conn.request_path == "/command", do: :command_hook, else: :http_hook
      CodingAgentFramework.Timeline.add(timeline, from, input["hook_event_name"], input)
      conn |> put_resp_content_type("application/json") |> send_resp(200, "{}")
    end
  end

  def start_link(_opts),
    do: Agent.start_link(fn -> {System.monotonic_time(:millisecond), []} end)

  @doc "Starts the listener under the test's supervisor. Answers its URL."
  def listen!(timeline) do
    port = TestHost.free_port()
    opts = [plug: {Listener, timeline}, ip: {127, 0, 0, 1}, port: port, startup_log: false]
    ExUnit.Callbacks.start_supervised!(Supervisor.child_spec({Bandit, opts}, id: :timeline))
    "http://127.0.0.1:#{port}"
  end

  @doc """
  The `hooks` settings that post every event to `url`. A compaction whose instructions hold
  `block` is also blocked by a `PreCompact` command hook: exit 2, with a reason on stderr.
  """
  def hooks(url, block) do
    curl = TestHost.program!(:curl)
    start = "'#{curl}' -s -m 5 --data-binary @- '#{url}/command'"

    refuse =
      ~s(case "$('#{TestHost.program!(:cat)}'\)" in *#{block}*\) ) <>
        ~s(echo "Blocked by the test's hook." >&2; exit 2;; esac)

    @http
    |> Map.new(&{&1, [%{hooks: [%{type: "http", url: url <> "/http", timeout: 10}]}]})
    |> Map.put("SessionStart", [%{hooks: [%{type: "command", command: start}]}])
    |> Map.update!("PreCompact", &(&1 ++ [%{hooks: [%{type: "command", command: refuse}]}]))
  end

  @doc "Adds one entry now."
  def add(timeline, from, what, data) do
    now = System.monotonic_time(:millisecond)

    Agent.update(timeline, fn {t0, entries} ->
      {t0, [%{ms: now - t0, from: from, what: what, data: data} | entries]}
    end)
  end

  @doc "The entries so far, oldest first."
  def entries(timeline), do: Agent.get(timeline, fn {_t0, entries} -> Enum.reverse(entries) end)

  @doc "The entries as lines, each long text cut to 200 characters."
  def text(timeline) do
    Enum.map_join(entries(timeline), "\n", fn e ->
      data = inspect(cut(e.data), limit: :infinity, printable_limit: :infinity)
      "#{e.ms} ms #{e.from} #{e.what} #{data}"
    end)
  end

  defp cut(text) when is_binary(text) and byte_size(text) > 200,
    do: String.slice(text, 0, 200) <> "… (#{byte_size(text)} bytes)"

  defp cut(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, cut(v)} end)
  defp cut(list) when is_list(list), do: Enum.map(list, &cut/1)
  defp cut(other), do: other
end
