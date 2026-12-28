defmodule CodingAgentFramework.MCPServicesTest do
  # No Claude Code: the test is the MCP client, with a token per agent, over a real `Services`
  # whose one host is this workstation. The service is a stand-in that records its pid, says
  # `up`, and echoes each line it reads, until it is ended.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.{Acts, Copies, Grants, MCP, Services}

  setup do
    dir = test_dir()
    on_exit(fn -> end_recorded(dir) end)
    wt = Path.join(dir, "wt")
    File.mkdir_p!(wt)
    File.mkdir_p!(Path.join(dir, "pids"))
    git = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {_, 0} = System.cmd(program!(:git), ["-C", wt, "init", "-q"], env: git)

    File.write!(Path.join(dir, "echo"), """
    : 2>/dev/null > "#{dir}/pids/$$" || exit 0
    echo up
    exec #{program!(:bash)} -c 'while IFS= read -r -t #{stand_in_idle()} l; do echo "got $l"; done' "$0"
    """)

    tree = [
      %{name: "app-main", project: "app", parent: nil},
      %{name: "app-fix", project: "app", parent: "app-main"},
      %{name: "app-other", project: "app", parent: "app-main"},
      %{name: "app-fix1", project: "app", parent: "app-fix"}
    ]

    grants = Grants.new(fn -> tree end)
    test = self()
    acts_db = Path.join(dir, "acts.db")
    acts = start_supervised!({Acts, db: acts_db, start_id: "t", host: "ws", instance: "s"})

    copies =
      start_supervised!(
        {Copies,
         dir: Path.join(dir, "copies"), programs: programs(), checkouts: %{"app" => "/src/app"}}
      )

    services =
      start_supervised!(
        {Services,
         dir: Path.join(dir, "services"),
         copies: copies,
         grants: grants,
         acts: acts,
         ended: fn _ -> false end,
         hosts: %{"ws" => %{programs: programs(), dir: Path.join(dir, "ws")}},
         workstation: "ws",
         tell: fn owner, text -> send(test, {:told, owner, text}) end,
         follow_env: git}
      )

    mcp =
      start_supervised!(
        {MCP,
         dir: dir,
         port: 4791,
         grants: grants,
         acts: acts,
         mailbox: {__MODULE__, :unused},
         delegates: {__MODULE__, :unused},
         services: {Services, services},
         workstation: "ws",
         tracker: {__MODULE__, :unused},
         stream: {__MODULE__, :unused},
         transcripts: nil,
         place: fn agent -> {:ok, %{project: "app", name: agent, worktree: wt}} end,
         live: fn _ -> :ok end,
         last_run: fn _ -> nil end,
         cap: 60_000,
         tool_timeout: 3_600_000,
         margin: 60_000,
         efforts: ~w(low medium high xhigh max)}
      )

    tokens =
      for a <- ~w(app-main app-fix app-other app-fix1 stray), into: %{} do
        {:ok, path} = MCP.issue(mcp, a)
        {a, JSON.decode!(File.read!(path))["mcpServers"]["caf"]["headers"]["x-caf-token"]}
      end

    %{mcp: mcp, tokens: tokens, services: services, dir: dir, acts: acts, wt: wt, git: git}
  end

  defp tool(c, agent, name, args) do
    body =
      JSON.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: name, arguments: args}
      })

    conn =
      Plug.Test.conn(:post, "/mcp", body)
      |> Plug.Conn.put_req_header("x-caf-token", c.tokens[agent])

    %{status: 200, resp_body: resp} = MCP.Plug.call(conn, MCP.Plug.init(mcp: c.mcp))
    %{"result" => %{"content" => [%{"text" => text} | items]}} = JSON.decode!(resp)

    # A log's lines come as their own text item, which the field names (F-436).
    case JSON.decode!(text) do
      %{"ok" => %{"text" => %{"text_item" => n}} = ok} ->
        %{"ok" => %{ok | "text" => Enum.at(items, n - 2)["text"]}}

      answer ->
        answer
    end
  end

  defp start(c, agent, args \\ %{}) do
    argv = [program!(:bash), Path.join(c.dir, "echo")]
    tool(c, agent, "service_start", Map.merge(%{"name" => "db", "argv" => argv}, args))
  end

  defp wait_line(c, agent, pattern),
    do:
      tool(c, agent, "service_wait", %{
        "name" => "db",
        "until" => %{"line" => pattern},
        "timeout" => 5_000
      })

  test "a service is the caller's, in its copy, and any agent reads it", c do
    args = %{"owner" => "app-other", "opts" => %{"keep" => true}}

    assert %{
             "ok" => %{
               "owner" => "app-fix",
               "state" => "running",
               "host" => "ws",
               "copy" => "app-fix",
               "keep" => true
             }
           } =
             start(c, "app-fix", args)

    assert tool(c, "app-other", "services", %{}) == %{
             "ok" => [
               %{
                 "name" => "db",
                 "host" => "ws",
                 "owner" => "app-fix",
                 "state" => "running",
                 "restarts" => 0,
                 "port" => nil,
                 "local" => nil,
                 "follow" => nil,
                 "served" => nil,
                 "failed" => nil
               }
             ]
           }

    assert %{"ok" => ["line", "up", 3]} = wait_line(c, "app-other", "^up$")

    assert %{"ok" => %{"text" => "up\n", "next" => 3}} =
             tool(c, "app-other", "service_logs", %{"name" => "db", "from" => 0})

    assert tool(c, "app-fix", "service_send", %{"name" => "db", "input" => "hi\n"}) == %{
             "ok" => "sent"
           }

    assert %{"ok" => ["line", "got hi", _]} = wait_line(c, "app-fix", "^got")

    assert [%{agent: "app-fix", tool: "service_start", state: "answered"} | _] = MCP.calls(c.mcp)
    assert %{"refused" => ["unknown_agent", "stray"]} = tool(c, "stray", "services", %{})
  end

  test "service_logs answers at most the window, and the next offset to read from", c do
    assert %{"ok" => %{"state" => "running"}} = start(c, "app-fix")
    assert %{"ok" => ["line", "up", 3]} = wait_line(c, "app-fix", "^up$")
    [log] = Path.wildcard(Path.join(c.dir, "**/services/db.log"))
    File.write!(log, String.duplicate("0123456789", 100_000), [:append])

    assert %{"ok" => %{"text" => text, "next" => 16_384}} =
             tool(c, "app-fix", "service_logs", %{"name" => "db", "from" => 0})

    assert byte_size(text) == 16_384

    assert %{"ok" => %{"text" => more, "next" => 32_768}} =
             tool(c, "app-fix", "service_logs", %{"name" => "db", "from" => 16_384})

    assert byte_size(more) == 16_384
  end

  # F-436: with no `from` the log's end, from its first whole line; `match` keeps the lines
  # holding its text, case kept, and `last` the newest of them.
  test "service_logs reads the log's end and keeps the last and the matching lines", c do
    assert %{"ok" => %{"state" => "running"}} = start(c, "app-fix")
    assert %{"ok" => ["line", "up", 3]} = wait_line(c, "app-fix", "^up$")
    [log] = Path.wildcard(Path.join(c.dir, "**/services/db.log"))
    # About 50 bytes a line, every 100th an error: the 16 KB window holds about 330 lines.
    line = &"line #{&1} #{String.duplicate(".", 40)}#{if rem(&1, 100) == 0, do: " Error"}\n"
    File.write!(log, Enum.map(1..2_000, line), [:append])
    size = File.stat!(log).size

    logs = &tool(c, "app-fix", "service_logs", Map.put(&1, "name", "db"))
    assert %{"ok" => %{"text" => text, "from" => from, "next" => ^size}} = logs.(%{})
    assert byte_size(text) < 16_384 and from == size - byte_size(text)
    assert String.ends_with?(text, line.(2_000))
    # The window starts inside a line; the text starts at the next line.
    assert binary_part(File.read!(log), from - 1, 6) == "\nline "

    assert logs.(%{"last" => 2}) ==
             %{"ok" => %{"text" => line.(1_999) <> line.(2_000), "from" => from, "next" => size}}

    errors = Enum.map_join([1_700, 1_800, 1_900, 2_000], line)
    assert %{"ok" => %{"text" => ^errors}} = logs.(%{"match" => "Error"})
    assert %{"ok" => %{"text" => text}} = logs.(%{"match" => "Error", "last" => 1})
    assert text == line.(2_000)
    assert %{"ok" => %{"text" => ""}} = logs.(%{"match" => "error"})

    # From an offset, the window from there; `from` is the caller's own and is not sent back.
    # Lines 1 to 329 are whole in it, and line 330 only its start.
    tens = "0 " <> String.duplicate(".", 40)

    assert logs.(%{"from" => 0, "match" => tens, "last" => 1}) ==
             %{"ok" => %{"text" => line.(320), "next" => 16_384}}

    assert logs.(%{"from" => 0, "match" => "line 5 "}) ==
             %{"ok" => %{"text" => line.(5), "next" => 16_384}}
  end

  test "each fix is refused where the tools table says", c do
    assert %{"refused" => ["unknown_agent", "stray"]} = start(c, "stray")
    assert %{"ok" => %{"owner" => "app-fix"}} = start(c, "app-fix")

    for {agent, t, args} <- [
          {"app-other", "service_send", %{"input" => "x\n"}},
          {"app-other", "service_stop", %{}},
          {"app-fix1", "service_restart", %{}},
          {"app-main", "service_hand", %{"to" => "app-other"}},
          {"app-fix", "service_hand", %{"to" => "app-other"}}
        ] do
      assert %{"refused" => _} = tool(c, agent, t, Map.put(args, "name", "db")), "#{agent} #{t}"
    end

    assert %{"ok" => %{"owner" => "app-fix1"}} =
             tool(c, "app-fix", "service_hand", %{"name" => "db", "to" => "app-fix1"})

    assert %{"ok" => %{"restarts" => 1, "state" => "running"}} =
             tool(c, "app-fix", "service_restart", %{"name" => "db"})

    assert %{"ok" => %{"state" => "ended"}} =
             tool(c, "app-fix", "service_stop", %{"name" => "db"})

    # F-126's new-4: each fix that acted is a row of `Acts`, claimed on the running process and
    # settled by its answer; the refused ones above were refused before any claim.
    assert {:ok, [restart, stop]} = Acts.rows(c.acts, target: "service:db")
    assert %{actor: "app-fix", act: "service_restart", outcome: "verified"} = restart
    assert %{actor: "app-fix", act: "service_stop", outcome: "verified"} = stop
    assert restart.state =~ ~s("restarts":0) and stop.state =~ ~s("restarts":1)
  end

  # F-130's new-3: the end an owner's end makes is a row of its own, actor `app`, with the
  # owner's end in its state; a kept service handed to the parent is no end, and no row.
  test "an owner's end that ends its service is an act of the app", c do
    assert %{"ok" => %{"owner" => "app-fix"}} = start(c, "app-fix")

    assert {:ok, %{"db" => {:ok, :ended}}} = Services.owner_ended(c.services, "app-fix")
    assert {:ok, [row]} = Acts.rows(c.acts, target: "service:db")
    assert %{actor: "app", act: "service_stop", status: "settled", outcome: "verified"} = row
    assert row.state =~ ~s("owner_ended":"app-fix") and row.state =~ ~s("restarts":0)

    # Once ended, a second owner's end finds nothing to take, and writes nothing.
    assert {:ok, ends} = Services.owner_ended(c.services, "app-fix")
    assert ends == %{}
    assert {:ok, [_]} = Acts.rows(c.acts, target: "service:db")
  end

  defp git!(c, dir, args) do
    git = ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@t" | args]
    {out, 0} = System.cmd(program!(:git), git, env: c.git, stderr_to_stdout: true)
    String.trim(out)
  end

  # F-710: the follow options reach `Services.start/5`. The first prepare runs within the call,
  # under an 11-minute bound, and `services` shows the branch and the commit it serves.
  test "a service that follows a branch starts at its head, prepared, and is listed so", c do
    origin = Path.join(c.dir, "origin.git")
    git!(c, c.dir, ["init", "-q", "--bare", "-b", "main", origin])
    File.write!(Path.join(c.wt, "page.txt"), "one\n")
    git!(c, c.wt, ["add", "-A"])
    git!(c, c.wt, ["commit", "-q", "-m", "one"])
    git!(c, c.wt, ["remote", "add", "origin", origin])
    git!(c, c.wt, ["push", "-q", "origin", "HEAD:main"])
    head = git!(c, c.wt, ["rev-parse", "HEAD"])
    marker = Path.join(c.dir, "prepared")
    prepare = [program!(:bash), "-c", ~s(echo "$CAF_SERVICE_COMMIT" > "#{marker}")]
    opts = %{"follow" => "main", "prepare" => prepare, "prepare_timeout" => 660_000}

    assert %{"ok" => %{"state" => "running"}} = start(c, "app-fix", %{"opts" => opts})
    assert File.read!(marker) == head <> "\n"

    assert %{"ok" => [row]} = tool(c, "app-other", "services", %{})
    assert %{"name" => "db", "follow" => "main", "served" => ^head, "failed" => nil} = row
    assert [%{bound: 660_000}] = Services.list(c.services)
  end

  test "bad arguments are refused before anything runs", c do
    bad = %{"refused" => ["bad", "args"]}
    bash = program!(:bash)

    for {t, args} <- [
          {"service_start", %{"name" => 5, "argv" => [bash]}},
          {"service_start", %{"name" => "db", "argv" => [bash], "opts" => %{"local" => 5}}},
          {"service_start", %{"name" => "db", "argv" => [bash], "timeout" => 60_001}},
          {"service_start", %{"name" => "db", "argv" => [bash], "timeout" => 0}},
          {"service_start", %{"name" => "db", "argv" => []}},
          {"service_start", %{"name" => "db", "argv" => [bash, 1]}},
          {"service_start", %{"name" => "db", "argv" => [bash], "opts" => "x"}},
          {"service_start", %{"name" => "db", "argv" => [bash], "opts" => %{"forward" => 0}}},
          {"service_start", %{"name" => "db", "argv" => [bash], "opts" => %{"keep" => "yes"}}},
          {"service_start", %{"name" => "db", "argv" => [bash], "opts" => %{"follow" => 5}}},
          {"service_start", %{"name" => "db", "argv" => [bash], "opts" => %{"prepare" => "x"}}},
          {"service_start", %{"name" => "db", "argv" => [bash], "opts" => %{"prepare" => [1]}}},
          {"service_start",
           %{"name" => "db", "argv" => [bash], "opts" => %{"prepare_timeout" => 0}}},
          # The first prepare runs within the call: its bound stays under the tool timeout's.
          {"service_start",
           %{"name" => "db", "argv" => [bash], "opts" => %{"prepare_timeout" => 3_540_001}}},
          {"service_send", %{"name" => "db", "input" => 3}},
          {"service_wait", %{"name" => "db", "until" => %{"line" => 1}, "timeout" => 100}},
          {"service_wait", %{"name" => "db", "until" => "exit", "timeout" => 60_001}},
          {"service_hand", %{"name" => "db"}},
          {"service_stop", %{"name" => 7}}
        ] do
      assert tool(c, "app-fix", t, args) == bad, "#{t} #{inspect(args)}"
    end

    for {args, reason} <- [
          {%{"from" => -1}, "from"},
          {%{"last" => 0}, "last"},
          {%{"last" => 1_001}, "last"},
          {%{"match" => ""}, "match"},
          {%{"match" => 5}, "match"}
        ] do
      assert tool(c, "app-fix", "service_logs", Map.put(args, "name", "db")) ==
               %{"refused" => ["bad", reason]}
    end

    assert Services.list(c.services) == []
  end

  test "a name's form, a local port and a timeout are Services' to answer", c do
    assert start(c, "app-fix", %{"name" => "../db"}) == %{"refused" => ["name", "../db"]}
    assert Services.list(c.services) == []

    # The one host is the workstation, which needs no forward: its port is the local one.
    assert %{"refused" => ["bad_forward", [5000, 5001]]} =
             start(c, "app-fix", %{"opts" => %{"forward" => 5000, "local" => 5001}})

    assert %{"ok" => %{"state" => "running", "local" => 5000}} =
             start(c, "app-fix", %{"opts" => %{"forward" => 5000}, "timeout" => 30_000})

    assert %{"refused" => ["local_taken", "db"]} =
             start(c, "app-fix", %{"name" => "web", "opts" => %{"forward" => 5000}})

    assert [%{name: "db"}] = Services.list(c.services)
  end

  test "each answer kind of Services is passed through unchanged", c do
    assert %{"ok" => %{"state" => "running"}} = start(c, "app-fix")

    assert tool(c, "app-fix", "service_stop", %{"name" => "nope"}) == %{
             "refused" => ["no_service", "nope"]
           }

    assert tool(c, "app-fix", "service_wait", %{
             "name" => "db",
             "until" => %{"line" => "^never"},
             "timeout" => 300
           }) ==
             %{"unknown" => "timeout"}

    assert %{"ok" => %{"state" => "ended"}} =
             tool(c, "app-main", "service_stop", %{"name" => "db"})

    assert tool(c, "app-fix", "service_wait", %{
             "name" => "db",
             "until" => "exit",
             "timeout" => 5_000
           }) == %{"ok" => "exited"}
  end
end
