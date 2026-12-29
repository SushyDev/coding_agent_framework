defmodule CodingAgentFramework.IntakeSecretPostsTest do
  # F-878, `model/tla/HookSecret.tla`'s `seen`: which secret each session posted last, and the
  # posts refused for their secret, both kept only while a previous secret is declared.
  use ExUnit.Case, async: true

  import CodingAgentFramework.IntakeSetup, only: [body: 2, settled: 1]
  import CodingAgentFramework.TestHost
  import CodingAgentFramework.TestLog

  alias CodingAgentFramework.Intake
  alias CodingAgentFramework.Intake.{RefusedPosts, SecretPosts, Secrets}

  doctest SecretPosts
  doctest RefusedPosts

  setup {CodingAgentFramework.IntakeSetup, :intake}

  @until ~U[2027-01-02 00:00:00Z]

  # An `Intake` with a previous secret declared, and its plug. The test holds the live sessions.
  defp declared(c, opts \\ []) do
    {:ok, live} = Agent.start_link(fn -> [] end)
    refused = RefusedPosts.new(["work", "home"])
    previous = %{until: @until, replaced: true, live: fn -> Agent.get(live, & &1) end}
    intake = c.start.([previous: Map.put(previous, :refused, refused)] ++ opts)

    check =
      Secrets.checker(Secrets.new("new-1", "old-1", @until), fn -> ~U[2027-01-01 00:00:00Z] end)

    plug = Intake.Plug.init(intake: intake, secret: check, refused: refused)
    %{intake: intake, plug: plug, live: live}
  end

  defp post(d, secret, event, session, path \\ "/hooks/work") do
    extra = %{"session_id" => session, "prompt_id" => "p", "source" => "resume"}
    conn = Plug.Test.conn(:post, path, body(event, extra))
    conn = %{conn | remote_ip: {127, 0, 0, 1}, req_headers: [{"x-caf-secret", secret}]}
    Intake.Plug.call(conn, d.plug).status
  end

  defp shown(d) do
    {:ok, %{posts: posts}} = Intake.secret_posts(d.intake)
    Map.new(posts, fn {{_account, session}, post} -> {session, post.secret} end)
  end

  test "only an http hook's post with the current secret shows a session as current", c do
    d = declared(c)
    assert shown(d) == %{}

    # A session's start hook reads the file, so it says nothing of what the session holds.
    assert post(d, "new-1", "SessionStart", "s1") == 200
    assert shown(d) == %{}

    # So does a waiter. `wait/4` is asked as the plug asks it, which would hold the request.
    stop = body("Stop", %{"session_id" => "s1"})
    assert {:ok, {:waiting, _, _, _, _}} = Intake.wait(d.intake, "work", stop, secret: :current)
    assert shown(d) == %{}

    assert post(d, "new-1", "UserPromptSubmit", "s1") == 200
    assert post(d, "old-1", "UserPromptSubmit", "s2") == 200
    assert shown(d) == %{"s1" => :current, "s2" => :previous}

    # The previous one counts from any hook: a waiter older than F-863 holds it itself.
    assert {:ok, _} = Intake.wait(d.intake, "work", stop, secret: :previous)
    assert shown(d) == %{"s1" => :previous, "s2" => :previous}

    assert {:ok, %{until: @until, replaced: true, posts: posts}} = Intake.secret_posts(d.intake)
    assert %{secret: :previous, previous_at: at} = posts[{"work", "s2"}]
    assert is_integer(at)
  end

  test "a post with the previous secret after one with the current shows as previous", c do
    d = declared(c)

    for {secret, want} <- [{"old-1", :previous}, {"new-1", :current}, {"old-1", :previous}] do
      assert post(d, secret, "UserPromptSubmit", "s1") == 200
      assert shown(d) == %{"s1" => want}
    end

    # One session id on two accounts is two sessions.
    assert post(d, "new-1", "UserPromptSubmit", "s1", "/hooks/home") == 200
    {:ok, %{posts: posts}} = Intake.secret_posts(d.intake)
    assert posts[{"work", "s1"}].secret == :previous
    assert %{secret: :current, previous_at: nil} = posts[{"home", "s1"}]
  end

  test "a session that ended goes, by its last hook or once no agent has it", c do
    d = declared(c, prune_every: 20)
    Agent.update(d.live, fn _ -> [{"work", "s1"}, {"work", "s2"}] end)
    for s <- ["s1", "s2"], do: assert(post(d, "old-1", "UserPromptSubmit", s) == 200)
    assert post(d, "old-1", "SessionEnd", "s1") == 200
    assert shown(d) == %{"s2" => :previous}

    # Killed, it posts no `SessionEnd`: the prune's own tick asks which sessions are live. The
    # next answer after the change is the prune's, so the test waits on that read.
    me = self()
    Agent.update(d.live, fn _ -> [] end)
    :erlang.trace(d.intake, true, [:receive, {:tracer, me}])
    assert_receive {:trace, _, :receive, :prune}, scaled(5_000)
    settled(d.intake)
    assert shown(d) == %{}
  end

  test "keeps no more than its cap", _c do
    posts =
      for n <- 1..1_001, reduce: SecretPosts.new() do
        posts -> SecretPosts.add(posts, {"work", "s#{n}"}, "Stop", :previous, n)
      end

    assert map_size(posts) == 1_000
    # One it has still changes.
    posts = SecretPosts.add(posts, {"work", "s1"}, "Stop", :current, 1_002)
    assert posts[{"work", "s1"}].secret == :current
  end

  test "with no previous secret declared, nothing is kept", c do
    intake = c.start.([])
    plug = Intake.Plug.init(intake: intake, secret: "new-1")
    d = %{intake: intake, plug: plug}

    assert post(d, "new-1", "UserPromptSubmit", "s1") == 200
    assert post(d, "old-1", "UserPromptSubmit", "s1") == 401
    assert Intake.secret_posts(intake) == {:refused, :no_previous_secret}
    assert :sys.get_state(intake, scaled(5_000)).secret_posts == %{}
  end

  test "a refused post is counted by a declared account's name, with no log line", c do
    d = declared(c)
    from = System.os_time(:millisecond)

    log =
      capture_log(fn ->
        for path <- ["/hooks/work", "/hooks/work/waiter", "/hooks/stranger", "/hooks/s-2"] do
          assert post(d, "other", "Stop", "s1", path) == 401
        end

        # Refused before the secret is judged: not counted.
        assert post(d, "other", "Stop", "s1", "/hooks/Work") == 404
        assert post(d, "new-1", "UserPromptSubmit", "s1") == 200
      end)

    refute log =~ "hooks"
    refute log =~ "refused"
    assert {:ok, %{refused: refused}} = Intake.secret_posts(d.intake)
    assert %{"work" => %{count: 2, last_at: at}, "home" => %{count: 0, last_at: nil}} = refused
    assert map_size(refused) == 2
    assert at in from..System.os_time(:millisecond)
  end
end
