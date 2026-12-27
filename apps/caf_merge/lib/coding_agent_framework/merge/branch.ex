defmodule CodingAgentFramework.Merge.Branch do
  @moduledoc """
  What becomes of a merged pull request's branch (`model/tla/MergeBranch.tla`). GitHub closes
  each open pull request whose base is a branch that is deleted. So `finish/2` points each of
  them at the merged one's own base first, and deletes the branch only once none is left on it.
  A pure module: `CodingAgentFramework.Merge` holds the row in `Acts` and gives the GitHub call.

  The steps:

  1. it reads the branch's head. No such branch: `"gone"`. A head other than the merged one is
     later work: the branch is kept, `:branch_moved`;
  2. it lists the open pull requests with that base, all pages, at most 5 of 100. A longer
     list is cut: nothing is changed and the branch is kept, `:list_cut`. None: step 4;
  3. it changes the base of each. After a refusal it goes on to the next. An answer that does
     not come ends it. With one not changed the branch is kept, `:requests_left`. With all
     changed it does steps 1 and 2 once more, so one opened meanwhile also keeps the branch;
  4. it deletes the branch.

  Any other answer keeps the branch, with that answer as `why`.

  **A known limit.** GitHub's delete takes no precondition. A push, or a pull request opened on
  the branch, between the last reads and the delete is not seen.
  """

  alias CodingAgentFramework.Merge

  # The most pages of a list, of the most requests GitHub gives on one.
  @pages 5
  @page 100
  # The most requests an answer names as left; `left_count` has them all.
  @left 20

  @typedoc "One GitHub call: the method, the path and the fields."
  @type call :: (String.t(), String.t(), keyword -> {:ok, integer, term} | {atom, term})
  @type done :: %{
          required(:branch) => String.t(),
          required(:moved) => [pos_integer],
          optional(:why) => term,
          optional(:left) => [%{pr: pos_integer, why: term}],
          optional(:left_count) => non_neg_integer
        }

  @doc """
  Finishes branch `job.ref` of `job.repo`, whose head `job.sha` was merged into `job.base`.
  `branch` in the answer is `"deleted"`, `"gone"`, `"unsafe_name"` (it is left alone) or
  `"kept"`. `moved` names the pull requests now on the new base. A kept one has `why`, the first
  #{@left} left on it as `left`, and `left_count`.

      Branch.finish(call, %{repo: "owner/app", ref: "feature/x", sha: "5d1c…", base: "main"})
      #=> %{branch: "deleted", moved: [13, 14]}
  """
  @spec finish(call, %{repo: String.t(), ref: String.t(), sha: String.t() | nil, base: String.t()}) ::
          done
  def finish(call, job) do
    case Merge.ref_path(job.ref) do
      {:ok, path} -> look(call, Map.put(job, :path, path), nil)
      :unsafe -> %{branch: "unsafe_name", moved: []}
    end
  end

  # `moved` is nil at the first look, and what was changed at the second, which changes nothing:
  # a request still listed then keeps the branch, also one changed before and put back.
  defp look(call, job, moved) do
    with :merged <- head(call, job), {:ok, listed} <- list(call, job, 1, []) do
      case {listed, moved} do
        {[], moved} -> delete(call, job, moved || [])
        {listed, nil} -> change(call, job, listed)
        {listed, moved} -> kept(:requests_left, moved, for(n <- listed, do: {n, :opened_since}))
      end
    else
      :gone -> %{branch: "gone", moved: moved || []}
      {:cut, listed} -> kept(:list_cut, moved || [], for(n <- listed, do: {n, :list_cut}))
      why -> kept(why, moved || [], [])
    end
  end

  defp head(call, %{sha: sha} = job) do
    path = String.replace_prefix(job.path, "git/refs/", "git/ref/")

    case call.("GET", "repos/#{job.repo}/#{path}", []) do
      {:ok, 200, %{"object" => %{"sha" => ^sha}}} -> :merged
      {:ok, 200, %{"object" => %{"sha" => _other}}} -> :branch_moved
      {:ok, 404, _} -> :gone
      other -> why(other)
    end
  end

  defp list(call, job, page, before) do
    query = URI.encode_query(state: "open", base: job.ref, per_page: @page, page: page)

    with {:ok, 200, pulls} when is_list(pulls) <-
           call.("GET", "repos/#{job.repo}/pulls?#{query}", []),
         # Only a request that names this base is one to change.
         true <- Enum.all?(pulls, &match?(%{"number" => _, "base" => %{"ref" => _}}, &1)),
         true <- Enum.all?(pulls, &(&1["base"]["ref"] == job.ref)) do
      listed = before ++ Enum.map(pulls, & &1["number"])

      cond do
        length(pulls) < @page -> {:ok, Enum.uniq(listed)}
        page == @pages -> {:cut, Enum.uniq(listed)}
        true -> list(call, job, page + 1, listed)
      end
    else
      false -> {:unknown, :bad_list}
      other -> why(other)
    end
  end

  defp change(call, job, listed) do
    {moved, left} = change(call, job, listed, [], [])
    if left == [], do: look(call, job, moved), else: kept(:requests_left, moved, left)
  end

  defp change(_call, _job, [], moved, left), do: {Enum.reverse(moved), Enum.reverse(left)}

  defp change(call, %{base: base} = job, [n | rest], moved, left) do
    case call.("PATCH", "repos/#{job.repo}/pulls/#{n}", base: base) do
      {:ok, 200, %{"base" => %{"ref" => ^base}}} ->
        change(call, job, rest, [n | moved], left)

      other ->
        case why(other) do
          {:refused, _} = why ->
            change(call, job, rest, moved, [{n, why} | left])

          why ->
            unasked = for m <- rest, do: {m, :not_asked}
            {Enum.reverse(moved), Enum.reverse(left, [{n, why} | unasked])}
        end
    end
  end

  defp delete(call, job, moved) do
    case call.("DELETE", "repos/#{job.repo}/#{job.path}", []) do
      {:ok, 204, _} -> %{branch: "deleted", moved: moved}
      other -> kept(why(other), moved, [])
    end
  end

  defp kept(why, moved, left) do
    named = for {n, why} <- Enum.take(left, @left), do: %{pr: n, why: why}
    %{branch: "kept", why: why, moved: moved, left: named, left_count: length(left)}
  end

  # Nothing was done for a 4xx, or for a call that did not run; any other answer is not known.
  defp why({:ok, status, _}) when status in 400..499, do: {:refused, {:github, status}}
  defp why({:ok, status, _}), do: {:unknown, {:github, status}}
  defp why({:refused, _} = refused), do: refused
  defp why({:unknown, _} = unknown), do: unknown
end
