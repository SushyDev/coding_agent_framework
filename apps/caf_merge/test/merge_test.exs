defmodule CodingAgentFramework.MergeTest do
  # The merge against a stand-in GitHub API: a plug behind Bandit that holds the pull requests,
  # and a stand-in `gh` that sends `gh api`'s request to it with curl and prints the answer as
  # `--include` does. No test reaches GitHub.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0, program!: 1]

  alias CodingAgentFramework.{Acts, Merge, TestHost}

  doctest Merge

  defmodule GitHub do
    @moduledoc false
    # The stand-in API. Its state: `pulls` (number to the pull request), `lose` (a merge whose
    # answer is lost: it merges, then drops the connection), `push` (a head pushed just before a
    # merge is done), `garbage` (a merge answered 200
    # with a body that is not JSON), and every request seen. Owners and names match without
    # case, as GitHub's do.
    import Plug.Conn

    def init(state), do: state

    def call(conn, state) do
      [repos, owner, name | rest] = String.split(conn.request_path, "/", trim: true)
      answer(conn, state, [repos, String.downcase(owner), String.downcase(name) | rest])
    end

    defp answer(conn, state, ["repos", "owner", "app", "pulls", n]) do
      seen(state, conn, %{})

      case Agent.get(state, & &1.pulls[n]) do
        nil -> reply(conn, 404, %{message: "Not Found"})
        pull -> reply(conn, 200, pull)
      end
    end

    defp answer(conn, state, ["repos", "owner", "app", "pulls", n, "merge"]) do
      {:ok, body, conn} = read_body(conn)
      fields = URI.decode_query(body)
      seen(state, conn, fields)

      outcome =
        Agent.get_and_update(state, fn s ->
          s = pushed(s, n)
          pull = s.pulls[n]

          cond do
            pull["merged"] ->
              {{405, %{message: "Pull Request is not mergeable"}}, s}

            fields["sha"] != pull["head"]["sha"] ->
              {{409, %{message: "Head branch was modified"}}, s}

            true ->
              merge(s, n)
          end
        end)

      case outcome do
        :lose -> Process.exit(self(), :kill)
        {status, body} -> reply(conn, status, body)
      end
    end

    defp answer(conn, state, ["repos", "owner", "app", "git", "refs", "heads" | _ref]) do
      seen(state, conn, %{})
      send_resp(conn, 204, "")
    end

    # A push that lands after the framework's last read, just before GitHub does the merge.
    defp pushed(%{push: nil} = s, _n), do: s
    defp pushed(s, n), do: %{put_in(s.pulls[n]["head"]["sha"], s.push) | push: nil}

    defp merge(s, n) do
      merged = %{s.pulls[n] | "merged" => true, "state" => "closed"}
      merged = Map.put(merged, "merge_commit_sha", "m-#{n}")
      s = put_in(s.pulls[n], merged)

      cond do
        s.lose -> {:lose, s}
        s.garbage -> {{200, "not json"}, s}
        true -> {{200, %{sha: "m-#{n}", merged: true}}, s}
      end
    end

    defp seen(state, conn, fields) do
      [config] = get_req_header(conn, "x-gh-config")
      request = %{method: conn.method, path: conn.request_path, fields: fields, config: config}
      Agent.update(state, &%{&1 | seen: &1.seen ++ [request]})
    end

    defp reply(conn, status, body) when is_binary(body), do: send_resp(conn, status, body)

    defp reply(conn, status, body) do
      conn |> put_resp_content_type("application/json") |> send_resp(status, JSON.encode!(body))
    end
  end

  setup do
    dir = test_dir()

    state =
      start_supervised!(
        {Agent, fn -> %{pulls: %{}, lose: false, push: nil, garbage: false, seen: []} end}
      )

    plug = {GitHub, state}

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    acts =
      start_supervised!(
        {Acts, db: Path.join(dir, "acts.db"), start_id: "s1", host: "ws", instance: "a"}
      )

    gh = stand_in(dir, port)
    programs = TestHost.programs(TestHost.host(), %{gh: gh})
    config = Path.join(dir, "gh")
    put(state, 7, "h1")

    new_at = fn check, origin ->
      {:ok, merge} =
        Merge.new(
          programs: programs,
          env: [{"GH_CONFIG_DIR", config}],
          acts: acts,
          projects: %{"app" => %{origin: origin, trunk: "main"}},
          check: check
        )

      merge
    end

    new = &new_at.(&1, "git@github.com:owner/app.git")
    %{state: state, acts: acts, new: new, new_at: new_at, config: config}
  end

  # `gh api --method <m> --include <path> [-f name=value]...` as the stand-in takes it.
  defp stand_in(dir, port) do
    path = Path.join(dir, "gh")
    curl = program!(:curl)
    url = "http://127.0.0.1:#{port}/$path"
    request = ~s(#{curl} -sS -i -X "$method" -H "x-gh-config: $GH_CONFIG_DIR")

    File.write!(path, """
    #!#{program!(:sh)}
    method=$3 path=$5
    shift 5
    fields=
    for word in "$@"; do
      [ "$word" = -f ] || fields="$fields&$word"
    done
    if [ -n "$fields" ]; then
      exec #{request} --data "${fields#&}" "#{url}"
    fi
    exec #{request} "#{url}"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp put(state, n, head, merged \\ false) do
    pull = %{
      "number" => n,
      "title" => "app: a change",
      "state" => if(merged, do: "closed", else: "open"),
      "merged" => merged,
      "merge_commit_sha" => if(merged, do: "m-#{n}"),
      "base" => %{"ref" => "main"},
      "head" => %{"sha" => head, "ref" => "feature/x", "repo" => %{"full_name" => "owner/app"}}
    }

    Agent.update(state, &put_in(&1.pulls["#{n}"], pull))
  end

  # Changes pull request `n` as a person on GitHub's page would.
  defp edit(state, n, path, value),
    do: Agent.update(state, &put_in(&1, [:pulls, "#{n}" | path], value))

  @put %{
    "merge_method" => "squash",
    "sha" => "h1",
    "commit_title" => "app: a change (#7)",
    "commit_message" => ""
  }

  defp seen(state), do: Agent.get(state, &for(r <- &1.seen, do: {r.method, r.path}))
  defp puts(state), do: Agent.get(state, &for(%{method: "PUT"} = r <- &1.seen, do: r.fields))
  defp pass(_args), do: :ok

  test "with no check every merge is refused, and nothing is read", %{new: new, state: state} do
    assert Merge.merge(new.(nil), "app-main", "app", 7) == {:refused, :no_merge_check}
    assert seen(state) == []
  end

  test "the app's check refuses, given the head it read, and nothing is claimed",
       %{new: new, state: state, acts: acts} do
    test = self()

    check = fn args ->
      send(test, {:checked, args})
      {:refused, :review_missing}
    end

    assert Merge.merge(new.(check), "app-main", "app", 7) == {:refused, :review_missing}

    assert_received {:checked,
                     %{
                       caller: "app-main",
                       project: "app",
                       repo: "owner/app",
                       pr: 7,
                       sha: "h1",
                       base: "main",
                       head_repo: "owner/app",
                       head_ref: "feature/x",
                       title: "app: a change"
                     }}

    assert seen(state) == [{"GET", "/repos/owner/app/pulls/7"}]
    assert Acts.rows(acts) == {:ok, []}
  end

  test "only the project's own repository is reachable", %{new: new, state: state} do
    merge = new.(&pass/1)
    assert Merge.merge(merge, "other-main", "other", 7) == {:refused, {:no_project, "other"}}
    assert Merge.merge(merge, "app-main", "app", "owner/other#7") == {:refused, {:bad, :pr}}
    assert seen(state) == []
  end

  test "merges once with the head read, deletes the branch, and writes the act",
       %{new: new, state: state, acts: acts, config: config} do
    merge = new.(&pass/1)
    assert Merge.merge(merge, "app-main", "app", 7) == {:ok, %{sha: "m-7", pr: 7}}

    assert seen(state) == [
             {"GET", "/repos/owner/app/pulls/7"},
             {"GET", "/repos/owner/app/pulls/7"},
             {"PUT", "/repos/owner/app/pulls/7/merge"},
             {"DELETE", "/repos/owner/app/git/refs/heads/feature/x"}
           ]

    assert puts(state) == [@put]
    assert Agent.get(state, &Enum.uniq(for r <- &1.seen, do: r.config)) == [config]

    assert {:ok, [row]} = Acts.rows(acts)

    assert %{
             actor: "app-main",
             target: "github:owner/app/pull/7",
             state: "head:h1",
             act: "merge",
             status: "settled",
             outcome: "verified",
             answer: "m-7"
           } = row

    assert %{"ref" => "deleted", "sha" => "h1", "pr" => 7} = JSON.decode!(row.detail)
    assert row.acted_at

    # A second call finds it merged, and sends nothing.
    assert Merge.merge(merge, "app-main", "app", 7) == {:ok, :already_merged}
    assert length(puts(state)) == 1
  end

  test "a head that moved after the check is refused, and the next head is merged",
       %{new: new, state: state, acts: acts} do
    # A push lands between the check and the request.
    check = fn %{sha: sha} ->
      if sha == "h1", do: put(state, 7, "h2")
      :ok
    end

    merge = new.(check)
    assert Merge.merge(merge, "app-main", "app", 7) == {:refused, :head_moved}
    assert {:ok, [moved]} = Acts.rows(acts)
    assert %{outcome: "failed", state: nil, acted_at: nil} = moved
    assert puts(state) == []

    # A push after the last read: GitHub refuses the request's head.
    Agent.update(state, &%{&1 | push: "h3"})
    assert Merge.merge(merge, "app-main", "app", 7) == {:refused, :head_moved}

    assert Merge.merge(merge, "app-main", "app", 7) == {:ok, %{sha: "m-7", pr: 7}}
    assert [%{"sha" => "h2"}, %{"sha" => "h3"}] = puts(state)
    assert {:ok, [_, %{outcome: "failed", state: nil}, %{outcome: "verified"}]} = Acts.rows(acts)
  end

  test "a lost answer is unknown, and the retry answers merged without a second request",
       %{new: new, state: state, acts: acts} do
    Agent.update(state, &%{&1 | lose: true})
    merge = new.(&pass/1)

    assert {:unknown, {:no_answer, _}} = Merge.merge(merge, "app-main", "app", 7)
    assert {:ok, [lost]} = Acts.rows(acts)
    assert %{status: "settled", outcome: "unknown", state: "head:h1"} = lost

    assert Merge.merge(merge, "app-main", "app", 7) == {:ok, %{sha: "m-7", pr: 7}}
    assert length(puts(state)) == 1

    assert {:ok, [_lost, read]} = Acts.rows(acts)
    assert %{outcome: "verified", state: "merged:m-7", answer: "m-7"} = read
  end

  test "a pull request merged elsewhere answers already merged", %{new: new, state: state} do
    put(state, 8, "h1", true)
    assert Merge.merge(new.(&pass/1), "app-main", "app", 8) == {:ok, :already_merged}
    assert Merge.merge(new.(&pass/1), "app-main", "app", 9) == {:refused, :no_pr}
    assert puts(state) == []
  end

  test "a base other than the trunk is refused before the check", %{new: new, state: state} do
    edit(state, 7, ["base", "ref"], "release")
    test = self()
    check = fn _ -> send(test, :checked) end
    assert Merge.merge(new.(check), "app-main", "app", 7) == {:refused, {:not_trunk, "release"}}
    refute_received :checked
    assert puts(state) == []
  end

  test "a base changed after the check is refused, and frees the head",
       %{new: new, state: state, acts: acts} do
    check = fn _ -> edit(state, 7, ["base", "ref"], "release") end
    assert Merge.merge(new.(check), "app-main", "app", 7) == {:refused, {:not_trunk, "release"}}
    assert puts(state) == []
    assert {:ok, [%{outcome: "failed", state: nil, acted_at: nil}]} = Acts.rows(acts)
  end

  test "a fork's pull request is refused before the check", %{new: new, state: state} do
    edit(state, 7, ["head", "repo", "full_name"], "someone/app")
    assert Merge.merge(new.(&pass/1), "app-main", "app", 7) == {:refused, :fork}
    edit(state, 7, ["head", "repo"], nil)
    assert Merge.merge(new.(&pass/1), "app-main", "app", 7) == {:refused, :fork}
    assert puts(state) == []
  end

  test "a branch whose name could reach another ref is not deleted",
       %{new: new, state: state, acts: acts} do
    edit(state, 7, ["head", "ref"], "main#x")
    assert Merge.merge(new.(&pass/1), "app-main", "app", 7) == {:ok, %{sha: "m-7", pr: 7}}
    refute Enum.any?(seen(state), &match?({"DELETE", _}, &1))
    assert {:ok, [row]} = Acts.rows(acts)
    assert %{"ref" => "unsafe_name"} = JSON.decode!(row.detail)

    for ref <- ~w(a..b /a a/ a.lock a%2f main#x),
        do: assert(Merge.ref_path(ref) == :unsafe, ref)

    assert Merge.ref_path("a b") == :unsafe
    assert Merge.ref_path("rel/v1.2_x-y") == {:ok, "git/refs/heads/rel/v1.2_x-y"}
  end

  test "the title edited after the check does not reach the commit",
       %{new: new, state: state} do
    check = fn _ -> edit(state, 7, ["title"], "edited\nby the author") end
    assert Merge.merge(new.(check), "app-main", "app", 7) == {:ok, %{sha: "m-7", pr: 7}}
    assert puts(state) == [@put]
  end

  test "the commit title is one line of at most 200 bytes" do
    long = String.duplicate("é", 150)
    title = Merge.title(long, 12)
    assert byte_size(title) <= 200 and String.valid?(title)
    assert String.ends_with?(title, "é (#12)")
    assert Merge.title("a\r\nb\tc", 1) == "a b c (#1)"
  end

  test "an owner and a name compare without case", %{new_at: new_at, state: state} do
    merge = new_at.(&pass/1, "git@github.com:Owner/App.git")
    assert Merge.merge(merge, "app-main", "app", 7) == {:ok, %{sha: "m-7", pr: 7}}
    assert {"PUT", "/repos/Owner/App/pulls/7/merge"} in seen(state)
  end

  test "a 200 whose body does not decode answers unknown, and keeps the head",
       %{new: new, state: state, acts: acts} do
    Agent.update(state, &%{&1 | garbage: true})
    assert {:unknown, {:github, 200, nil}} = Merge.merge(new.(&pass/1), "app-main", "app", 7)
    assert {:ok, [%{outcome: "unknown", state: "head:h1"}]} = Acts.rows(acts)
  end
end
