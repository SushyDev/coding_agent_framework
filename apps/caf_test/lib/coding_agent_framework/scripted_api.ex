defmodule CodingAgentFramework.ScriptedApi do
  @moduledoc """
  A scripted model and account service on loopback, for the CLI tier (`mix test.cli`): the
  pinned Claude Code runs against it, never against a real model or a real account.

  One listener on `127.0.0.1` and a free port answers two kinds of request:

  - **The Messages API**, in plain HTTP, which the CLI reaches through `ANTHROPIC_BASE_URL`.
  - **The account calls**, which ignore the base URL (`docs/cli-screens.md`, Endpoints;
    F-506's new-20). The CLI sends them through `HTTPS_PROXY` as `CONNECT`, and this server
    ends their TLS with a leaf certificate from an authority made at start, in `dir`. The CLI
    trusts it through `NODE_EXTRA_CA_CERTS` in its own environment only. Nothing is forwarded:
    a call no answer names gets a 404.

  `env/1` names the variables a CLI needs to reach it. Each instance is its own process with no
  name; the caller's test starts it under `start_supervised/1`.

  **The script** is data, a map of scenario name to steps. The CLI's prompt names the scenario:
  the last user text `go <name>` picks it, and each `tool_result` after it moves one step on, as
  in F-506's hand runs. A request with no tools (a title, a summary) gets a short text. A step
  is one of:

  - `{:text, text}`: an answer, ended `end_turn`; `{:text, text, tokens}` reports that many
    input tokens, so the CLI takes its context to be that large;
  - `{:tool, name, input}`: a short text and one `tool_use`, ended `tool_use`;
  - `{:tools, [{name, input}]}`: as `:tool`, with one `tool_use` for each, in one answer;
  - `{:limit, window, seconds}`: a 429 with the unified `rejected` headers for `window`
    (`"five_hour"`, `"seven_day"`, `"seven_day_opus"` or `"seven_day_sonnet"`), its reset that
    many seconds after the server starts. Until that reset every request of the step gets the
    same 429, and every allowed answer names that reset for the window, at 95 % used, as the
    real window does. After it the scenario goes on to the next step, as the real limit ends.
    So the step a request is at depends only on the script and the clock;
  - `{:limit_soon, window, seconds}`: as `{:limit, …}`, its reset that many seconds after the
    scenario's first request, so a reset seconds away is not spent while the tree starts;
  - `{:error, status}`: an error body of the status's type (529 `overloaded_error`, 500
    `api_error`, 401 `authentication_error`, 403 `permission_error`, 400
    `invalid_request_error`); `{:error, status, message}` names its message, for the texts the
    CLI matches (`docs/build-notes/F-545.md`);
  - `{:stall, ms}`: no answer; the connection closes after `ms`, past the CLI's
    `API_TIMEOUT_MS`;
  - `{:usage, tokens, step}`: a `:text` or `:tool` step whose answer reports `tokens` input
    tokens, so the CLI reads its context as that full (F-884). `{:cached, tokens}` reports them
    as written to a one-hour prompt cache: the CLI compacts an idle session only while it takes
    its cache to be warm, which no answer without cached tokens makes it do (F-895);
  - `{:judged, outcome, step}`: a `:tool` step whose answer also carries the server's verdict on
    the call, `:flagged` or `:not_flagged`, as auto mode reads it from `safeguard_results`. An
    answer without one leaves auto mode with no verdict, and then 2.1.354 asks a person where
    a flagged call is denied (F-995);
  - `{:hold, ms, step}`: the answer's status and first events, then nothing until `release/1`,
    `ms` at most, then the rest: a test acts while the answer is under way (F-884). A step that
    streams no events is answered whole once released.

  A request that asks for a compaction (a message after the last answer holds "Your summary
  should include the following sections:") gets a summary with one section per numbered
  heading of the prompt's `<summary>` example, in its order, whatever the scenario. Its log
  entry's scenario is `"compact"` and its `titles` are those headings, so a test sees what the
  prompt asked for.
  `compact:` scripts those answers instead (F-884): a list of steps, one per compaction request
  in the order they come, where `:summary` is that summary. A request past its end gets it too,
  unless the last step is `{:always, step}`, which answers every request from there on. A
  compaction fails only so: after one 400 the CLI asks for the summary again.

  Every answer carries the `anthropic-ratelimit-unified-*` headers the CLI reads for its limits
  and its status line. Their names and values are F-506's measured set (`docs/cli-screens.md`,
  Endpoints, the `/v1/messages` row, and S-67, S-68 and S-72): an allowed answer holds both
  windows as above, and a 429 holds the window's `rejected` status, reset and utilization, and
  overage `rejected` with the reason `out_of_credits`. The `/api/oauth/usage` answer stays at
  low use; no scenario here reads it.

      {:ok, api} = start_supervised({ScriptedApi, dir: dir, script: %{"lim" => [{:limit, "five_hour", 60}]}})
      ScriptedApi.env(api)
      #=> [{"ANTHROPIC_BASE_URL", "http://127.0.0.1:40123"}, {"HTTPS_PROXY", …}, …]
  """

  use GenServer

  alias CodingAgentFramework.TestHost

  # The hosts the account calls went to in F-506 (`docs/cli-screens.md`, Endpoints).
  @hosts ~w(api.anthropic.com *.anthropic.com platform.claude.com *.claude.com *.claude.ai
            github.com raw.githubusercontent.com)
  @recv 30_000

  @doc """
  Starts the server. Options: `dir:` (where the authority's `ca.pem` goes), `script:` (the
  scenarios), `compact:` (the compaction requests' steps, none by default), `sent:` (a folder
  where each Messages request's body is kept as the CLI sent it, `0001.json` the first; none by
  default), and `accounts:`, a map of `{method, host, path}` to `{status, body}` that replaces the default account answers
  (`answers/0`).
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def child_spec(opts),
    do: %{id: {__MODULE__, make_ref()}, start: {__MODULE__, :start_link, [opts]}}

  @doc "The variables a CLI's environment needs to reach this server and trust its authority."
  def env(api) do
    %{port: port, ca: ca} = GenServer.call(api, :info)
    url = "http://127.0.0.1:#{port}"

    [
      {"ANTHROPIC_BASE_URL", url},
      {"HTTPS_PROXY", url},
      {"HTTP_PROXY", url},
      {"NO_PROXY", "127.0.0.1,localhost"},
      {"NODE_EXTRA_CA_CERTS", ca},
      {"SSL_CERT_FILE", ca}
    ]
  end

  @doc """
  The requests served so far, oldest first, each `%{method:, host:, path:, scenario:, status:, token:}`
  (`host` is nil for the Messages API, `scenario` nil for an account call). `token` is the
  request's bearer token, or nil: which login the CLI used. A Messages API request also has
  `asked:`, its messages after the last answer, each `%{role:, size:, head:}` with the text's
  bytes and first characters: what a test shows of a request the script did not know.
  """
  def requests(api), do: GenServer.call(api, :requests)

  @doc "Lets every answer a `:hold` step holds now go on. Answers how many it released."
  def release(api), do: GenServer.call(api, :release)

  @doc """
  Replaces account answers from now on, as `start_link/1`'s `accounts:` does: a plan that
  lapses or comes back mid-session.
  """
  def put_accounts(api, answers), do: GenServer.call(api, {:put_accounts, answers})

  @doc """
  Answers every later model request that brings `token` with a 401, as the real service does once
  a token's time has passed (F-891).
  """
  def refuse_token(api, token), do: GenServer.call(api, {:refuse_token, token})

  @doc """
  The account answers by default, each placeholder: the onboarding checks, a Max plan's profile
  (`docs/cli-screens.md`, the `/api/oauth/profile` row), and the usage of both windows (the
  `/api/oauth/usage` row).
  """
  def answers do
    in_hours = &(DateTime.utc_now() |> DateTime.add(&1 * 3600) |> DateTime.to_iso8601())

    %{
      {"GET", "api.anthropic.com", "/api/hello"} => {200, %{}},
      {"GET", "platform.claude.com", "/v1/oauth/hello"} => {200, %{}},
      {"GET", "api.anthropic.com", "/api/oauth/profile"} =>
        {200,
         %{
           account: %{
             uuid: "00000000-0000-4000-8000-000000000507",
             email: "cli-tier@example.invalid",
             display_name: "CLI tier",
             has_claude_max: true,
             has_claude_pro: false
           },
           organization: %{
             uuid: "00000000-0000-4000-8000-000000000508",
             name: "CLI tier",
             organization_type: "claude_max",
             billing_type: "stripe_subscription",
             rate_limit_tier: "default_claude_max_20x"
           }
         }},
      {"GET", "api.anthropic.com", "/api/oauth/usage"} =>
        {200,
         %{
           five_hour: %{utilization: 2, resets_at: in_hours.(2)},
           seven_day: %{utilization: 41, resets_at: in_hours.(96)},
           seven_day_opus: nil,
           seven_day_sonnet: nil,
           extra_usage: %{is_enabled: false, monthly_limit: nil, used_credits: nil}
         }}
    }
  end

  @impl true
  def init(opts) do
    {:ok, _} = Application.ensure_all_started(:ssl)
    dir = Keyword.fetch!(opts, :dir)
    File.mkdir_p!(dir)
    {ca, tls} = authority(dir)
    port = TestHost.free_port()

    {:ok, listen} =
      :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    server = self()
    spawn_link(fn -> accept(listen, server, tls) end)

    # A limit's reset is fixed from the start, as the real window's is: every answer before it
    # names the same reset, which `Usage` checks a limit against (F-498).
    started = System.os_time(:second)

    script =
      Map.new(Keyword.fetch!(opts, :script), fn {name, steps} ->
        {name,
         Enum.map(steps, fn
           {:limit, window, seconds} -> {:limit, window, started + seconds}
           step -> step
         end)}
      end)

    {:ok,
     %{
       port: port,
       ca: ca,
       listen: listen,
       script: script,
       compact: Keyword.get(opts, :compact, []),
       held: [],
       refused: [],
       accounts: Map.merge(answers(), Keyword.get(opts, :accounts, %{})),
       log: [],
       sent: opts[:sent],
       first: %{}
     }}
  end

  @impl true
  def handle_call(:info, _from, s), do: {:reply, Map.take(s, [:port, :ca]), s}
  def handle_call(:requests, _from, s), do: {:reply, Enum.reverse(s.log), s}

  def handle_call(:release, _from, s) do
    for pid <- s.held, do: send(pid, :release)
    {:reply, length(s.held), %{s | held: []}}
  end

  def handle_call({:account, method, host, path, token}, _from, s) do
    {status, body} = Map.get(s.accounts, {method, host, path}, {404, not_found()})
    entry = %{method: method, host: host, path: path, scenario: nil, status: status, token: token}
    {:reply, {status, [], JSON.encode!(body)}, %{s | log: [entry | s.log]}}
  end

  def handle_call({:put_accounts, answers}, _from, s),
    do: {:reply, :ok, %{s | accounts: Map.merge(s.accounts, answers)}}

  def handle_call({:refuse_token, token}, _from, s),
    do: {:reply, :ok, %{s | refused: [token | s.refused]}}

  def handle_call({:messages, request, token, body}, {from, _tag}, s) do
    if s.sent, do: keep(s.sent, body)
    now = System.os_time(:second)

    {name, s} =
      case scenario(request, Map.keys(s.script)) do
        {key, _} = name -> {name, %{s | first: Map.put_new(s.first, key, now)}}
        :side -> {:side, s}
      end

    script = resolve(s.script, s.first)

    {answer, entry} =
      case compaction(request) do
        nil ->
          {answer(name, script, now),
           %{scenario: if(name == :side, do: :side, else: elem(name, 0))}}

        titles ->
          served = Enum.count(s.log, &(&1.scenario == "compact"))
          step = compact_step(s.compact, served)
          {step(step, titles, script, now), %{scenario: "compact", titles: titles}}
      end

    answer =
      if token in s.refused,
        do: error(401, "OAuth token has expired."),
        else: answer

    answer = if request["stream"] == true, do: answer, else: whole(answer)
    s = if match?({:hold, _, _}, answer), do: %{s | held: [from | s.held]}, else: s

    entry =
      Map.merge(
        %{
          method: "POST",
          host: nil,
          path: "/v1/messages",
          status: status(answer),
          token: token,
          asked: Enum.map(turn(request), &shape/1)
        },
        entry
      )

    {:reply, answer, %{s | log: [entry | s.log]}}
  end

  # One server answers one request at a time, so the files are in the order they came.
  defp keep(dir, body) do
    File.mkdir_p!(dir)
    n = length(File.ls!(dir)) + 1
    File.write!(Path.join(dir, String.pad_leading("#{n}", 4, "0") <> ".json"), body)
  end

  defp compact_step([{:always, step} | _], _served), do: step
  defp compact_step([], _served), do: :summary
  defp compact_step([step | _], 0), do: step
  defp compact_step([_ | steps], served), do: compact_step(steps, served - 1)

  defp status({:hold, _ms, answer}), do: status(answer)
  defp status(answer), do: elem(answer, 0)

  # A `:limit_soon` step's reset counts from its scenario's first request; before that request
  # the step is `:pending`, which no answer names.
  defp resolve(script, first) do
    Map.new(script, fn {name, steps} ->
      {name,
       Enum.map(steps, fn
         {:limit_soon, window, seconds} when is_map_key(first, name) ->
           {:limit, window, first[name] + seconds}

         {:limit_soon, window, _} ->
           {:pending, window}

         step ->
           step
       end)}
    end)
  end

  # The headings a compaction prompt asks for, from its `<summary>` example; nil when the
  # request asks for no compaction. The prompt is looked for in every message after the last
  # answer: a request of 2.1.322's was not known by its last message alone (F-884).
  defp compaction(request) do
    prompt = "Your summary should include the following sections:"

    if text = request |> turn() |> Enum.map(&said/1) |> Enum.find(&(&1 =~ prompt)) do
      # The instructions name the tag around the example too: the example is the `<summary>`
      # block with the most headings.
      text
      |> String.split("</summary>")
      |> Enum.map(&(&1 |> String.split("<summary>") |> List.last() |> headings()))
      |> Enum.max_by(&length/1)
    end
  end

  # The messages after the last answer, whatever their role.
  defp turn(%{"messages" => messages}) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(&1["role"] != "assistant"))
    |> Enum.reverse()
  end

  defp turn(_request), do: []

  defp said(%{"content" => text}) when is_binary(text), do: text

  defp said(%{"content" => blocks}) when is_list(blocks),
    do: Enum.map_join(blocks, "\n", &(&1["text"] || ""))

  defp said(_message), do: ""

  defp shape(message) do
    text = said(message)
    %{role: message["role"], size: byte_size(text), head: String.slice(text, 0, 80)}
  end

  defp headings(text) do
    for [n, title] <- Regex.scan(~r/^(\d+)\. ([^\n:]+):[ \t]*$/m, text, capture: :all_but_first),
        do: {String.to_integer(n), title}
  end

  defp summary(titles, script, now) do
    sections =
      Enum.map_join(titles, "\n\n", fn {n, title} -> "#{n}. #{title}:\n   Scripted #{n}." end)

    text = "<analysis>\nScripted.\n</analysis>\n\n<summary>\n#{sections}\n</summary>"
    reply([{:text, text}], "end_turn", script, now)
  end

  # The step a request is at, a pure function of the script and the clock: each limit step
  # whose reset passed counts as done.
  defp answer(:side, script, now), do: reply([{:text, "Scripted title"}], "end_turn", script, now)

  defp answer({name, step}, script, now) do
    steps = Map.get(script, name, [])
    passed = Enum.count(steps, &match?({:limit, _, at} when at <= now, &1))

    step(Enum.at(steps, step + passed, {:text, "Done."}), [], script, now)
  end

  # One step's answer; `titles` are a compaction request's headings, for `:summary`.
  defp step(step, titles, script, now) do
    case step do
      :summary ->
        summary(titles, script, now)

      {:text, text} ->
        reply([{:text, text}], "end_turn", script, now)

      {:text, text, tokens} ->
        reply([{:text, text}], "end_turn", script, now, tokens)

      {:tool, tool, input} ->
        reply([{:text, "Calling #{tool}."}, {:tool, tool, input}], "tool_use", script, now)

      {:tools, calls} ->
        tools = for {tool, input} <- calls, do: {:tool, tool, input}
        reply([{:text, "Calling #{length(calls)} tools."} | tools], "tool_use", script, now)

      {:usage, tokens, {:text, text}} ->
        reply([{:text, text}], "end_turn", script, now, tokens)

      {:usage, tokens, {:tool, tool, input}} ->
        blocks = [{:text, "Calling #{tool}."}, {:tool, tool, input}]
        reply(blocks, "tool_use", script, now, tokens)

      {:judged, outcome, {:tool, _, _} = step} ->
        judged(step(step, titles, script, now), outcome)

      {:hold, ms, step} ->
        {:hold, ms, step(step, titles, script, now)}

      {:limit, window, at} ->
        limit(window, at)

      {:error, status} ->
        error(status)

      {:error, status, message} ->
        error(status, message)

      {:stall, ms} ->
        {:stall, ms}
    end
  end

  # The scenario a request names: `:side` for one with no tools, else the last `go <name>` that
  # names a scenario, and the tool results after it. caf may wrap a prompt (a delivery's marker
  # after it), so the name is found in the text, not at its end. A tool result and the next
  # prompt can share one user message: the prompt wins (F-506).
  defp scenario(%{"tools" => [_ | _], "messages" => messages}, names) do
    messages
    |> Enum.filter(&(&1["role"] == "user"))
    |> Enum.reduce({"text", 0}, fn message, {name, step} ->
      case go(message["content"], names) do
        {:go, new} -> {new, 0}
        :tool_result -> {name, step + 1}
        :other -> {name, step}
      end
    end)
  end

  defp scenario(_request, _names), do: :side

  defp go(text, names) when is_binary(text), do: go_text(text, names)

  defp go(blocks, names) when is_list(blocks) do
    texts = for %{"type" => "text", "text" => t} <- blocks, do: go_text(t, names)

    case Enum.find(Enum.reverse(texts), &match?({:go, _}, &1)) do
      {:go, _} = go -> go
      nil -> if Enum.any?(blocks, &(&1["type"] == "tool_result")), do: :tool_result, else: :other
    end
  end

  defp go(_, _names), do: :other

  defp go_text(text, names) do
    found =
      for [name] <- Regex.scan(~r/\bgo ([a-z0-9][a-z0-9_-]*)/, text, capture: :all_but_first),
          name in names,
          do: name

    if found == [], do: :other, else: {:go, List.last(found)}
  end

  # An answer as `{status, headers, body}`; the body is streamed as server-sent events.
  defp reply(blocks, stop, script, now, tokens \\ 1200) do
    usage = Map.merge(%{output_tokens: 20, cache_read_input_tokens: 0}, input(tokens))
    message = %{id: "msg_#{System.unique_integer([:positive])}", type: "message"}
    message = Map.merge(message, %{role: "assistant", model: "claude-sonnet-5-5", content: []})

    start = %{
      type: "message_start",
      message: Map.merge(message, %{stop_reason: nil, usage: usage})
    }

    events =
      [{"message_start", start}] ++
        Enum.flat_map(Enum.with_index(blocks), &block/1) ++
        [
          {"message_delta",
           %{type: "message_delta", delta: %{stop_reason: stop}, usage: %{output_tokens: 20}}},
          {"message_stop", %{type: "message_stop"}}
        ]

    body =
      Enum.map_join(events, fn {name, data} ->
        "event: #{name}\ndata: #{JSON.encode!(data)}\n\n"
      end)

    {200, [{"content-type", "text/event-stream"} | allowed(script, now)], body}
  end

  # The answer with the server's verdict on its one call, in the event that ends the message.
  defp judged({200, headers, body}, outcome) do
    [_, id] = Regex.run(~r/"id":"(toolu_\d+)"/, body)
    verdict = %{type: "evaluated", outcome: outcome, explanation: "Scripted verdict"}
    status = %{type: "available", tool_uses: %{id => verdict}}
    results = [%{type: "dangerous_tool_use", status: status}]

    lines =
      for line <- String.split(body, "\n") do
        with "data: " <> json <- line,
             %{"type" => "message_delta"} = event <- JSON.decode!(json) do
          "data: " <> JSON.encode!(put_in(event, ["delta", "safeguard_results"], results))
        else
          _other -> line
        end
      end

    {200, headers, Enum.join(lines, "\n")}
  end

  defp input({:cached, tokens}) do
    %{
      input_tokens: 10,
      cache_creation_input_tokens: tokens,
      cache_creation: %{ephemeral_1h_input_tokens: tokens, ephemeral_5m_input_tokens: 0}
    }
  end

  defp input(tokens), do: %{input_tokens: tokens}

  # A request that is not streamed (auto mode's check of an action) gets the same answer as one
  # JSON message.
  defp whole({200, [_ | headers], body}) do
    events = for "data: " <> json <- String.split(body, "\n"), do: JSON.decode!(json)
    [%{"message" => message} | _] = events
    blocks = for %{"content_block" => b} <- events, do: b
    deltas = for %{"type" => "content_block_delta", "delta" => d} <- events, do: d

    content =
      Enum.zip_with(blocks, deltas, fn
        %{"type" => "text"} = b, d -> %{b | "text" => d["text"]}
        b, d -> %{b | "input" => JSON.decode!(d["partial_json"])}
      end)

    [stop] = for %{"type" => "message_delta", "delta" => d} <- events, do: d["stop_reason"]
    message = %{message | "content" => content, "stop_reason" => stop}
    {200, [{"content-type", "application/json"} | headers], JSON.encode!(message)}
  end

  defp whole({:hold, ms, answer}), do: {:hold, ms, whole(answer)}
  defp whole(error), do: error

  defp block({{:text, text}, i}),
    do: [
      {"content_block_start",
       %{type: "content_block_start", index: i, content_block: %{type: "text", text: ""}}},
      {"content_block_delta",
       %{type: "content_block_delta", index: i, delta: %{type: "text_delta", text: text}}},
      {"content_block_stop", %{type: "content_block_stop", index: i}}
    ]

  defp block({{:tool, name, input}, i}) do
    id = "toolu_#{System.unique_integer([:positive])}"
    use = %{type: "tool_use", id: id, name: name, input: %{}}
    json = %{type: "input_json_delta", partial_json: JSON.encode!(input)}

    [
      {"content_block_start", %{type: "content_block_start", index: i, content_block: use}},
      {"content_block_delta", %{type: "content_block_delta", index: i, delta: json}},
      {"content_block_stop", %{type: "content_block_stop", index: i}}
    ]
  end

  # Both windows: a window with a scripted limit still ahead names its reset at 95 % used;
  # another is at low use, as F-506's allowed answers had it, its reset 2 h or 4 days away.
  defp allowed(script, now) do
    ahead = for {_, steps} <- script, {:limit, w, at} <- steps, at > now, do: {short(w), at}
    {five, five_used} = window_of(ahead, "5h", now + 2 * 3600, "0.02")
    {week, week_used} = window_of(ahead, "7d", now + 4 * 86_400, "0.41")

    unified("allowed", five, "five_hour") ++
      window("5h", "allowed", five, five_used) ++ window("7d", "allowed", week, week_used)
  end

  defp window_of(ahead, short, reset, used) do
    case for({^short, at} <- ahead, do: at) do
      [] -> {reset, used}
      resets -> {Enum.min(resets), "0.95"}
    end
  end

  # A window's short name in the header names: the model windows are weekly.
  defp short("five_hour"), do: "5h"
  defp short(_weekly), do: "7d"

  defp limit(window, reset) do
    headers =
      [{"content-type", "application/json"}] ++
        unified("rejected", reset, window) ++
        window(short(window), "rejected", reset, "1.0") ++
        [
          {"anthropic-ratelimit-unified-overage-status", "rejected"},
          {"anthropic-ratelimit-unified-overage-disabled-reason", "out_of_credits"}
        ]

    body = %{type: "error", error: %{type: "rate_limit_error", message: "limit"}}
    {429, headers, JSON.encode!(body)}
  end

  defp unified(status, reset, claim),
    do: [
      {"anthropic-ratelimit-unified-status", status},
      {"anthropic-ratelimit-unified-reset", "#{reset}"},
      {"anthropic-ratelimit-unified-representative-claim", claim}
    ]

  defp window(short, status, reset, used),
    do: [
      {"anthropic-ratelimit-unified-#{short}-status", status},
      {"anthropic-ratelimit-unified-#{short}-reset", "#{reset}"},
      {"anthropic-ratelimit-unified-#{short}-utilization", used}
    ]

  @errors %{
    400 => {"invalid_request_error", "scripted bad request"},
    401 => {"authentication_error", "invalid x-api-key"},
    403 => {"permission_error", "forbidden"},
    529 => {"overloaded_error", "Overloaded"}
  }

  defp error(status, message \\ nil) do
    {type, default} = Map.get(@errors, status, {"api_error", "Internal server error"})
    message = message || default
    body = %{type: "error", error: %{type: type, message: message}}
    {status, [{"content-type", "application/json"}], JSON.encode!(body)}
  end

  defp not_found, do: %{type: "error", error: %{type: "not_found_error", message: "scripted"}}

  # A scratch authority and one leaf for every account host, made per instance; only the CLI's
  # own environment names the authority.
  defp authority(dir) do
    names = Enum.map(@hosts, &{:dNSName, String.to_charlist(&1)})
    san = {:Extension, {2, 5, 29, 17}, false, names}
    opts = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    chain = %{root: opts, intermediates: [], peer: [extensions: [san]] ++ opts}
    data = :public_key.pkix_test_data(chain)
    ca = Path.join(dir, "ca.pem")
    pem = for der <- data[:cacerts], do: {:Certificate, der, :not_encrypted}
    File.write!(ca, :public_key.pem_encode(pem))
    {ca, [cert: data[:cert], key: data[:key]]}
  end

  defp accept(listen, server, tls) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        pid = spawn_link(fn -> receive(do: (:go -> connection(socket, server, tls))) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept(listen, server, tls)

      {:error, :closed} ->
        :ok
    end
  end

  defp connection(socket, server, tls) do
    plain = {fn -> :gen_tcp.recv(socket, 0, @recv) end, &:gen_tcp.send(socket, &1)}

    case head(plain, "") do
      {:ok, "CONNECT " <> rest} ->
        host = rest |> String.split([" ", ":"]) |> hd()
        :gen_tcp.send(socket, "HTTP/1.1 200 Connection established\r\n\r\n")

        with {:ok, t} <- :ssl.handshake(socket, tls, @recv),
             do: serve({fn -> :ssl.recv(t, 0, @recv) end, &:ssl.send(t, &1)}, server, host, "")

      {:ok, data} ->
        serve(plain, server, nil, data)

      _closed ->
        :ok
    end
  end

  # Requests on one connection, kept alive, each answered whole.
  defp serve(io, server, host, buffer) do
    with {:ok, data} <- head(io, buffer),
         [head, rest] = String.split(data, "\r\n\r\n", parts: 2),
         [line | lines] = String.split(head, "\r\n"),
         [method, target | _] = String.split(line, " "),
         headers = Map.new(lines, &header/1),
         {:ok, body, rest} <- body(io, rest, String.to_integer(headers["content-length"] || "0")) do
      path = target |> URI.parse() |> Map.fetch!(:path)

      token = bearer(headers["authorization"])

      answer =
        if host,
          do: GenServer.call(server, {:account, method, host, path, token}),
          else: GenServer.call(server, {:messages, decode(body), token, body})

      respond(io, server, host, rest, answer)
    end
  end

  # A stalled answer is a server that never answers in time: the connection closes after `ms`
  # with nothing sent, as the CLI sees an upstream timeout.
  defp respond(_io, _server, _host, _rest, {:stall, ms}) do
    receive do
    after
      ms -> :ok
    end
  end

  # A held answer sends its head and its first two events (the message's start and its block's),
  # so the CLI reads an answer under way, then waits for `release/1`.
  defp respond({_, send} = io, server, host, rest, {:hold, ms, answer}) do
    text = text(answer)

    first =
      case String.split(text, "\n\n", parts: 3) do
        [one, two, _] -> byte_size(one) + byte_size(two) + 4
        _ -> 0
      end

    <<now::binary-size(^first), later::binary>> = text
    if first > 0, do: send.(now)

    receive do
      :release -> :ok
    after
      ms -> :ok
    end

    send.(later)
    serve(io, server, host, rest)
  end

  defp respond({_, send} = io, server, host, rest, answer) do
    send.(text(answer))
    serve(io, server, host, rest)
  end

  defp text({status, out, payload}) do
    lines = ["HTTP/1.1 #{status} Scripted", "content-length: #{byte_size(payload)}"]

    lines =
      lines ++ ["request-id: req_scripted"] ++ Enum.map(out, fn {k, v} -> "#{k}: #{v}" end)

    Enum.join(lines, "\r\n") <> "\r\n\r\n" <> payload
  end

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, %{} = request} -> request
      _ -> %{}
    end
  end

  defp bearer("Bearer " <> token), do: token
  defp bearer(_), do: nil

  defp header(line) do
    [name, value] = String.split(line, ":", parts: 2)
    {String.downcase(name), String.trim(value)}
  end

  defp head({recv, _} = io, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      {:ok, buffer}
    else
      with {:ok, more} <- recv.(), do: head(io, buffer <> more)
    end
  end

  defp body(_io, have, length) when byte_size(have) >= length,
    do: {:ok, binary_part(have, 0, length), binary_part(have, length, byte_size(have) - length)}

  defp body({recv, _} = io, have, length) do
    with {:ok, more} <- recv.(), do: body(io, have <> more, length)
  end
end
