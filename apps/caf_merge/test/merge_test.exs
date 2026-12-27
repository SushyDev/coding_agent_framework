defmodule CodingAgentFramework.MergeTest do
  # The merge against a stand-in GitHub API: a plug behind Bandit that holds the pull requests,
  # and a stand-in `gh` that sends `gh api`'s request to it with curl and prints the answer as
  # `--include` does. No test reaches GitHub.
  use ExUnit.Case, async: true

  import CodingAgentFramework.TestHost, only: [test_dir: 0, program!: 1, scaled: 1]

  alias CodingAgentFramework.{Acts, Merge, TestHost}

  doctest Merge

  defmodule GitHub do
    @moduledoc false
    # The stand-in API. Its state: `pulls` (number to the pull request), `lose` (a merge whose
    # answer is lost: it merges, then drops the connection), `push` (a head pushed just before a
    # merge is done), `garbage` (a merge answered 200
    # with a body that is not JSON), `refs` (branch to its head), `before` (called with each
    # request's method and path before it is answered; it may answer in its place), and every
    # request seen. Owners and names match without case, as GitHub's do. A branch's delete closes
    # each open pull request based on it.
    import Plug.Conn

    def init(state), do: state

    def call(conn, state) do
      [repos, owner, name | rest] = String.split(conn.request_path, "/", trim: true)
      before = Agent.get(state, & &1.before)

      case before.(conn.method, Enum.join(rest, "/")) do
        :lose -> Process.exit(self(), :kill)
        status when is_integer(status) -> reply(conn, status, %{message: "Refused"})
        _ -> answer(conn, state, [repos, String.downcase(owner), String.downcase(name) | rest])
      end
    end

    defp answer(conn, state, ["repos", "owner", "app", "pulls"]) do
      seen(state, conn, %{})
      q = URI.decode_query(conn.query_string)
      {size, page} = {String.to_integer(q["per_page"]), String.to_integer(q["page"])}

      pulls =
        for {_, p} <- Agent.get(state, & &1.pulls),
            p["state"] == q["state"] and p["base"]["ref"] == q["base"],
            do: p

      sorted = Enum.sort_by(pulls, & &1["number"])
      reply(conn, 200, Enum.slice(sorted, (page - 1) * size, size))
    end

    defp answer(%{method: "PATCH"} = conn, state, ["repos", "owner", "app", "pulls", n]) do
      {:ok, body, conn} = read_body(conn)
      %{"base" => base} = fields = URI.decode_query(body)
      seen(state, conn, fields)
      Agent.update(state, &put_in(&1, [:pulls, n, "base", "ref"], base))
      reply(conn, 200, Agent.get(state, & &1.pulls[n]))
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

    defp answer(conn, state, ["repos", "owner", "app", "git", "ref", "heads" | ref]) do
      seen(state, conn, %{})

      case Agent.get(state, & &1.refs[Enum.join(ref, "/")]) do
        nil -> reply(conn, 404, %{message: "Not Found"})
        sha -> reply(conn, 200, %{object: %{sha: sha}})
      end
    end

    defp answer(conn, state, ["repos", "owner", "app", "git", "refs", "heads" | ref]) do
      seen(state, conn, %{})
      ref = Enum.join(ref, "/")

      Agent.update(state, fn s ->
        closed = fn
          {n, %{"base" => %{"ref" => ^ref}} = p} -> {n, %{p | "state" => "closed"}}
          kept -> kept
        end

        %{s | refs: Map.delete(s.refs, ref), pulls: Map.new(s.pulls, closed)}
      end)

      send_resp(conn, 204, "")
    end

    # A push that lands after the framework's last read, just before GitHub does the merge.
    defp pushed(%{push: nil} = s, _n), do: s

    defp pushed(s, n) do
      s = put_in(s.refs[s.pulls[n]["head"]["ref"]], s.push)
      %{put_in(s.pulls[n]["head"]["sha"], s.push) | push: nil}
    end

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
        {Agent,
         fn ->
           none = fn _method, _path -> :ok end
           state = %{pulls: %{}, refs: %{}, before: none}
           Map.merge(state, %{lose: false, push: nil, garbage: false, seen: []})
         end}
      )

    plug = {GitHub, state}

    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    acts = acts(dir, "s1")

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
    %{state: state, acts: acts, new: new, new_at: new_at, config: config, dir: dir}
  end

  defp acts(dir, start_id) do
    opts = [db: Path.join(dir, "acts.db"), start_id: start_id, host: "ws", instance: "a"]
    start_supervised!({Acts, opts})
  end

  # The framework's restart: `merge` on the same table under a new start.
  defp restarted(merge, dir) do
    :ok = stop_supervised(Acts)
    %{merge | acts: acts(dir, "s2")}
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

    Agent.update(state, &put_in(put_in(&1.pulls["#{n}"], pull).refs["feature/x"], head))
  end

  # Open pull requests based on branch `base`, of branches that nothing here reads.
  defp stack(state, numbers, base \\ "feature/x", repo \\ "owner/app") do
    for n <- numbers do
      pull = %{
        "number" => n,
        "title" => "app: on top",
        "state" => "open",
        "merged" => false,
        "merge_commit_sha" => nil,
        "base" => %{"ref" => base},
        "head" => %{"sha" => "t#{n}", "ref" => "top/#{n}", "repo" => %{"full_name" => repo}}
      }

      Agent.update(state, &put_in(&1.pulls["#{n}"], pull))
    end
  end

  defp before(state, fun), do: Agent.update(state, &%{&1 | before: fun})
  defp branch(state), do: Agent.get(state, & &1.refs["feature/x"])

  # Each stacked request's state and base, by number.
  defp stacked(state, numbers) do
    pulls = Agent.get(state, & &1.pulls)
    for n <- numbers, do: {n, pulls["#{n}"]["state"], pulls["#{n}"]["base"]["ref"]}
  end

  # Changes pull request `n` as a person on GitHub's page would.
  defp edit(state, n, path, value),
    do: Agent.update(state, &put_in(&1, [:pulls, "#{n}" | path], value))

  @merged %{sha: "m-7", pr: 7, branch: "deleted", moved: []}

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
    assert Merge.merge(merge, "app-main", "app", 7) == {:ok, @merged}

    assert seen(state) == [
             {"GET", "/repos/owner/app/pulls/7"},
             {"GET", "/repos/owner/app/pulls/7"},
             {"PUT", "/repos/owner/app/pulls/7/merge"},
             {"GET", "/repos/owner/app/git/ref/heads/feature/x"},
             {"GET", "/repos/owner/app/pulls"},
             {"DELETE", "/repos/owner/app/git/refs/heads/feature/x"}
           ]

    assert puts(state) == [@put]
    assert Agent.get(state, &Enum.uniq(for r <- &1.seen, do: r.config)) == [config]

    assert {:ok, [row, branch]} = Acts.rows(acts)

    assert %{
             actor: "app-main",
             target: "github:owner/app/pull/7",
             state: "head:h1",
             act: "merge",
             status: "settled",
             outcome: "verified",
             answer: "m-7"
           } = row

    assert %{"branch" => "owed", "sha" => "h1", "pr" => 7} = JSON.decode!(row.detail)
    assert %{act: "merge_branch", state: "branch:h1", outcome: "verified"} = branch
    assert %{"branch" => "deleted", "ref" => "feature/x"} = JSON.decode!(branch.detail)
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

    assert Merge.merge(merge, "app-main", "app", 7) == {:ok, @merged}
    assert [%{"sha" => "h2"}, %{"sha" => "h3"}] = puts(state)

    assert {:ok, [_, %{outcome: "failed", state: nil}, %{outcome: "verified"}]} =
             Acts.rows(acts, act: "merge")
  end

  test "a lost answer is unknown, and the retry answers merged without a second request",
       %{new: new, state: state, acts: acts} do
    Agent.update(state, &%{&1 | lose: true})
    merge = new.(&pass/1)

    assert {:unknown, {:no_answer, _}} = Merge.merge(merge, "app-main", "app", 7)
    assert {:ok, [lost]} = Acts.rows(acts)
    assert %{status: "settled", outcome: "unknown", state: "head:h1"} = lost

    assert Merge.merge(merge, "app-main", "app", 7) == {:ok, @merged}
    assert length(puts(state)) == 1

    assert {:ok, [_lost, read]} = Acts.rows(acts, act: "merge")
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
    unsafe = %{@merged | branch: "unsafe_name"}
    assert Merge.merge(new.(&pass/1), "app-main", "app", 7) == {:ok, unsafe}
    refute Enum.any?(seen(state), &match?({"DELETE", _}, &1))
    assert {:ok, [%{outcome: "verified"}]} = Acts.rows(acts, act: "merge_branch")

    for ref <- ~w(a..b /a a/ a.lock a%2f main#x),
        do: assert(Merge.ref_path(ref) == :unsafe, ref)

    assert Merge.ref_path("a b") == :unsafe
    assert Merge.ref_path("rel/v1.2_x-y") == {:ok, "git/refs/heads/rel/v1.2_x-y"}
  end

  test "the title edited after the check does not reach the commit",
       %{new: new, state: state} do
    check = fn _ -> edit(state, 7, ["title"], "edited\nby the author") end
    assert Merge.merge(new.(check), "app-main", "app", 7) == {:ok, @merged}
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
    assert Merge.merge(merge, "app-main", "app", 7) == {:ok, @merged}
    assert {"PUT", "/repos/Owner/App/pulls/7/merge"} in seen(state)
  end

  test "a 200 whose body does not decode answers unknown, and keeps the head",
       %{new: new, state: state, acts: acts} do
    Agent.update(state, &%{&1 | garbage: true})
    assert {:unknown, {:github, 200, nil}} = Merge.merge(new.(&pass/1), "app-main", "app", 7)
    assert {:ok, [%{outcome: "unknown", state: "head:h1"}]} = Acts.rows(acts)
  end

  # F-985: GitHub closes each open pull request based on a branch that is deleted.
  describe "the merged branch" do
    test "is deleted once each open request on it has the merged one's base",
         %{new: new, state: state} do
      stack(state, [13])
      stack(state, [14], "feature/x", "someone/app")
      stack(state, [20], "release")

      assert merge(new) == {:ok, %{@merged | moved: [13, 14]}}
      assert branch(state) == nil

      assert stacked(state, [13, 14, 20]) ==
               [{13, "open", "main"}, {14, "open", "main"}, {20, "open", "release"}]

      assert [_, _, _, _, "GET", "PATCH", "PATCH", "GET", "GET", "DELETE"] =
               for({method, _} <- seen(state), do: method)
    end

    test "stays when a change is refused, and a later call finishes it without a second merge",
         %{new: new, state: state, acts: acts} do
      stack(state, [13, 14])
      before(state, fn method, path -> if {method, path} == {"PATCH", "pulls/13"}, do: 422 end)

      why = {:refused, {:github, 422}}

      assert merge(new) ==
               {:ok,
                %{
                  sha: "m-7",
                  pr: 7,
                  branch: "kept",
                  why: :requests_left,
                  moved: [14],
                  left: [%{pr: 13, why: why}],
                  left_count: 1
                }}

      assert branch(state) == "h1"
      assert stacked(state, [13]) == [{13, "open", "feature/x"}]

      assert {:ok, [%{outcome: "verified", answer: "m-7"}, kept]} = Acts.rows(acts)
      assert %{act: "merge_branch", outcome: "not_verified", reason: "requests_left"} = kept

      before(state, fn _, _ -> :ok end)
      assert merge(new) == {:ok, %{@merged | moved: [13]}}
      assert stacked(state, [13, 14]) == [{13, "open", "main"}, {14, "open", "main"}]
      assert branch(state) == nil
      assert length(puts(state)) == 1

      # Done, it is left alone: a branch made again under its name stays.
      Agent.update(state, &put_in(&1.refs["feature/x"], "h1"))
      assert merge(new) == {:ok, :already_merged}
      assert branch(state) == "h1"
    end

    test "stays when a change or the delete has no answer", %{new: new, state: state} do
      stack(state, [13, 14])
      before(state, fn method, _ -> if method == "PATCH", do: :lose end)

      assert {:ok, %{branch: "kept", moved: [], left: left, left_count: 2}} = merge(new)
      assert [%{pr: 13, why: {:unknown, {:no_answer, _}}}, %{pr: 14, why: :not_asked}] = left

      before(state, fn method, _ -> if method == "DELETE", do: :lose end)

      assert {:ok, %{branch: "kept", why: {:unknown, {:no_answer, _}}, moved: [13, 14]}} =
               merge(new)

      assert branch(state) == "h1"
    end

    test "stays when the list has no answer, and nothing is changed",
         %{new: new, state: state} do
      stack(state, [13])
      before(state, fn method, path -> if {method, path} == {"GET", "pulls"}, do: 502 end)

      assert {:ok, %{branch: "kept", why: {:unknown, {:github, 502}}, left: []}} = merge(new)
      assert stacked(state, [13]) == [{13, "open", "feature/x"}]
      assert branch(state) == "h1"
    end

    test "has every page of its list read, and a list past the last page changes nothing",
         %{new: new, state: state} do
      numbers = Enum.to_list(101..201)
      stack(state, numbers)
      assert merge(new) == {:ok, %{@merged | moved: numbers}}
      assert Enum.all?(stacked(state, numbers), &match?({_, "open", "main"}, &1))

      put(state, 7, "h2")
      stack(state, 1001..1500)

      assert {:ok, %{branch: "kept", why: :list_cut, moved: []} = cut} = merge(new)
      assert %{left_count: 500, left: [%{pr: 1001, why: :list_cut} | _] = left} = cut
      assert length(left) == 20
      assert Enum.all?(stacked(state, 1001..1500), &match?({_, "open", "feature/x"}, &1))
      assert branch(state) == "h2"
    end

    test "stays with commits pushed after the merge", %{new: new, state: state} do
      stack(state, [13])

      before(state, fn method, path ->
        if {method, path} == {"GET", "git/ref/heads/feature/x"},
          do: Agent.update(state, &put_in(&1.refs["feature/x"], "h9"))
      end)

      assert {:ok, %{branch: "kept", why: :branch_moved, moved: []}} = merge(new)
      assert branch(state) == "h9"
      assert stacked(state, [13]) == [{13, "open", "feature/x"}]
    end

    test "stays for a request opened while the others were changed",
         %{new: new, state: state} do
      stack(state, [13])
      before(state, fn method, _ -> if method == "PATCH", do: stack(state, [15]) end)

      assert {:ok, %{branch: "kept", why: :requests_left, moved: [13], left: left}} = merge(new)
      assert left == [%{pr: 15, why: :opened_since}]
      assert stacked(state, [15]) == [{15, "open", "feature/x"}]
    end

    test "that is gone is said to be gone", %{new: new, state: state} do
      before(state, fn method, _ ->
        if method == "PUT", do: Agent.update(state, &%{&1 | refs: %{}})
      end)

      assert merge(new) == {:ok, %{@merged | branch: "gone"}}
    end

    test "is worked on by one call at a time", %{new: new, state: state} do
      stack(state, [13])
      first = held_at_patch(new, state)
      assert merge(new) == {:refused, {:claimed, "app-main"}}

      send(first.plug, :go)
      assert Task.await(first.task, scaled(10_000)) == {:ok, %{@merged | moved: [13]}}
    end

    test "is finished by a call after a restart, with no second merge",
         %{new: new, state: state, dir: dir} do
      stack(state, [13])
      merge = new.(&pass/1)
      first = held_at_patch(new, state)

      # The merge is told in its row before the branch's calls.
      assert {:ok, [%{status: "settled", outcome: "verified", answer: "m-7"}, open]} =
               Acts.rows(merge.acts)

      assert %{act: "merge_branch", status: "claimed"} = open

      Task.shutdown(first.task, :brutal_kill)
      send(first.plug, :go)
      before(state, fn _, _ -> :ok end)
      merge = restarted(merge, dir)

      assert {:ok, %{sha: "m-7", pr: 7, branch: "deleted"}} =
               Merge.merge(merge, "app-main", "app", 7)

      assert stacked(state, [13]) == [{13, "open", "main"}]
      assert length(puts(state)) == 1
    end

    # Shorter than the held answer, which never comes.
    @subject_bound 1_000
    test "stays when its calls take longer than their bound",
         %{new: new, state: state, acts: acts} do
      stack(state, [13])
      test = self()

      before(state, fn method, _ ->
        if method == "PATCH" do
          ref = Process.monitor(test)
          receive do: ({:DOWN, ^ref, _, _, _} -> :lose)
        end
      end)

      merge = %{new.(&pass/1) | branch_timeout: @subject_bound}

      assert {:ok, %{sha: "m-7", branch: "kept"}} = Merge.merge(merge, "app-main", "app", 7)
      assert branch(state) == "h1"
      assert {:ok, [%{outcome: "verified"}, %{outcome: "not_verified"}]} = Acts.rows(acts)
    end

    test "of a merge by an older build is left alone once that merge was verified",
         %{new: new, state: state, acts: acts} do
      target = "github:owner/app/pull/7"
      {:ok, id} = Acts.claim(acts, "app-main", target, "head:h1", :merge, detail: %{sha: "h1"})
      Acts.acted(acts, id, answer: "m-7", detail: %{ref: "deleted"})
      Acts.settle(acts, id, :verified)
      put(state, 7, "h1", true)

      assert merge(new) == {:ok, :already_merged}
      assert branch(state) == "h1"
    end

    test "of a merge that a restart cut goes only at the head its row names",
         %{new: new, state: state, acts: acts, dir: dir} do
      target = "github:owner/app/pull/7"
      {:ok, _} = Acts.claim(acts, "app-main", target, "head:h1", :merge, detail: %{sha: "h1"})
      merge = restarted(new.(&pass/1), dir)

      put(state, 7, "h2", true)

      assert {:ok, %{sha: "m-7", branch: "kept", why: :branch_moved}} =
               Merge.merge(merge, "app-main", "app", 7)

      put(state, 7, "h1", true)
      assert Merge.merge(merge, "app-main", "app", 7) == {:ok, @merged}
      assert branch(state) == nil
      assert puts(state) == []
    end
  end

  defp merge(new), do: Merge.merge(new.(&pass/1), "app-main", "app", 7)

  # A merge whose first change of a base waits in GitHub until the test sends `:go`.
  defp held_at_patch(new, state) do
    test = self()

    before(state, fn method, _ ->
      if method == "PATCH" do
        send(test, {:held, self()})
        receive do: (:go -> :ok)
      end
    end)

    task = Task.async(fn -> merge(new) end)
    assert_receive {:held, plug}, scaled(10_000)
    %{task: task, plug: plug}
  end
end
