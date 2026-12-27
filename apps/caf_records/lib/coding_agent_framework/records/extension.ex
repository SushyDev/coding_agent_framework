defmodule CodingAgentFramework.Records.Extension do
  @moduledoc """
  The `records` verb (F-430; `docs/design.md`, "Records"), which the library ships as an
  extension (`CodingAgentFramework.Extension`): one tool, `records`, its acts as `act`. The app
  registers it in its config as `{CodingAgentFramework.Records.Extension, []}` and scopes it as
  any other (option `scope:`); the tree starts the part it calls, `:records`.

  **Token-light answers** (F-428): a record is one line, `[[FEAT-12]] Title (triage, p1)`, with
  only the fields that are set (a feature's type as `type bug`, F-578); a list or a search is such lines, at most 50, and a last line
  `<shown> of <count>; after: <cursor>` only when more match; a `get` is the record's line, who
  made it and how long ago, and its links as lines grouped by type (`in` before a link to it,
  `broken` on one whose end is deleted), its body only with `body: true`; a search's match is
  one line of the body. No answer carries a linked record's body or a history. A refusal is the
  part's own, with its fields.

  **Changes and plans** (F-883). `changes` gives a project's facts past `after`, a line each, at
  most 50, and always ends with `after: <id>`, the `after` of the next call, then `, more` when
  there is a next page. That id is also a plan's `seen`; a `list`, `search` or `get` gives
  its own as a last line `seen: <id>` only with `seen: true`, a `get` before the body, which may
  hold such a line itself. The project is always named: `""` for the
  records with none, `"*"` for all. A step of a `plan` has the fields of its single act, by the
  same names, and a `reason`. The caller is who the endpoint says, never a field of the call.

      iex> alias CodingAgentFramework.Records.Extension
      iex> Extension.line(%{key: "FEAT-3", title: "Dark mode", kind: "feature", status: "triage", priority: 1, deleted_at: nil})
      "[[FEAT-3]] Dark mode (triage, p1)"
      iex> Extension.line(%{key: "KB-2", title: "Themes", kind: "knowledge", status: nil, priority: nil, deleted_at: nil})
      "[[KB-2]] Themes"
      iex> Extension.line(%{key: "WORK-4", title: "Login fails", kind: "feature", status: "backlog", priority: nil, type: "bug", deleted_at: nil})
      "[[WORK-4]] Login fails (backlog, type bug)"
  """

  @behaviour CodingAgentFramework.Extension

  alias CodingAgentFramework.{Records, RepoActs}

  @acts ~w(create get list link unlink move search mark edit place plan changes)
  @page 50
  # A plan's step by its fields' names in the verb: those of the single acts. A name that is not
  # here is refused, so no text of an agent's becomes an atom, and no step names a caller.
  @fields Map.new(
            ~w(act reason kind title body project priority type ref key from to before last
               container member release)a,
            &{Atom.to_string(&1), &1}
          )
  @keys ~w(key from to before container member)
  # The acts on a records repo the app configures (F-492), served by that repo's own process.
  @repo "repo"

  @description """
  Records: features (FEAT-n), knowledge articles (KB-n), proofs (PRF-n), releases (REL-n), and \
  typed links between them. Write a record in chat as [[KEY]], never its title. \
  An operator's request is a feature: create one with asked: true, or mark it. \
  A feature may have a type, when the instance declares types. \
  act: create (kind, title; body, project, priority, type, asked) | get (key; body: true) | \
  list (kind, status, type, project, linked {key, type, direction in|out}, after, limit) | \
  link, unlink (from, type, to; type contains|proves|relates|blocks|supersedes|split_from; \
  a contains link: before a member, or last) | \
  move (key; status and reason, priority, or type) | search (text; kind, after) | \
  edit (key; title, body, reason) | place (container, member; before a member, or last) | \
  changes (project, "" none, "*" all; after, limit) | \
  plan: all steps or none (key: a new name of yours, the same to send it again; project; \
  seen: the id from changes, or from get, list, search with seen: true; steps: at most 50 \
  {act: create|edit|move|link|unlink|place, reason, that act's fields}; a create names the plan's project and takes no asked; its ref: "x" is \
  the key {ref: "x"} in later steps) | \
  mark (key: a feature filed to, or none with a reason) | \
  repo (repo, op: an act the repo declares or next_number, args; then: {op, args} runs after \
  the first succeeds; next_number takes args folder and prefix). A repo call with a then \
  answers at once ok{call, outcome: message}; its lines or its refusal arrive as one message, \
  'Outcome of your records call <call>: ...'.\
  """

  @impl true
  def bundle(opts, part) do
    tool = %{
      name: "records",
      description: @description,
      schema: schema(),
      later: &then?/1,
      place: :instance,
      call: fn
        caller, %{"act" => @repo} = args -> repo(part.({:repo_acts, args["repo"]}), caller, args)
        caller, args -> call(part.(:records), caller, args)
      end
    }

    Map.merge(%{name: "records", tools: [tool]}, Map.new(Keyword.take(opts, [:scope])))
  end

  defp schema do
    str = %{type: "string"}
    int = %{type: "integer", minimum: 0}

    %{
      type: "object",
      properties: %{
        act: %{type: "string", enum: @acts ++ [@repo]},
        kind: %{type: "string", enum: Map.keys(Records.kinds())},
        title: str,
        body: %{type: ["string", "boolean"]},
        project: str,
        priority: int,
        asked: %{type: "boolean"},
        key: str,
        status: %{type: ["string", "array"], items: str},
        reason: str,
        from: str,
        # A link's type for link and unlink; a feature's type for create, move and list.
        type: str,
        to: str,
        text: str,
        linked: %{
          type: "object",
          properties: %{key: str, type: str, direction: %{type: "string", enum: ~w(out in)}}
        },
        before: str,
        last: %{type: "boolean"},
        container: str,
        member: str,
        seen: %{type: ["integer", "boolean"]},
        steps: %{type: "array", items: %{type: "object"}},
        after: int,
        limit: %{type: "integer", minimum: 1, maximum: 50},
        repo: str,
        op: str,
        args: %{type: "object"},
        then: %{type: "object", properties: %{op: str, args: %{type: "object"}}}
      },
      required: ["act"]
    }
  end

  @doc """
  Serves one call of the verb as `caller` on the part `records` (nil when it is not running):
  `{:ok, text}`, or the part's refusal.
  """
  @spec call(pid | nil, String.t(), map) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def call(nil, _caller, _args), do: {:unknown, :no_records}

  def call(records, caller, %{"act" => act} = a) when act in @acts,
    do: act(records, caller, act, a)

  def call(_records, _caller, _args), do: {:refused, {:bad, :act}}

  @doc """
  Serves the act `repo` as `caller` on that repo's process (`CodingAgentFramework.RepoActs`,
  nil when the config names no such repo): `op` and its `args`, and a `then` act in the same
  turn. Answers each act's last line, a line each, or for `next_number` the reserved key,
  prefix and number. Who may reach the repo is the repo's own rule.
  """
  @spec repo(pid | nil, String.t(), map) ::
          {:ok, String.t()} | {:refused, term} | {:unknown, term}
  def repo(nil, _caller, a), do: {:refused, {:no_repo, a["repo"]}}

  def repo(server, caller, %{"op" => "next_number"} = a) do
    with {:ok, args} <- object(a["args"], :args),
         {:ok, n} <- RepoActs.next_number(server, caller, args["folder"], args["prefix"]),
         do: {:ok, "#{args["prefix"]}#{n}"}
  end

  def repo(server, caller, %{"op" => op} = a) when is_binary(op) do
    with {:ok, args} <- object(a["args"], :args),
         {:ok, steps} <- steps({op, args}, a["then"]),
         {:ok, lines} <- RepoActs.run(server, caller, steps),
         do: {:ok, Enum.join(lines, "\n")}
  end

  def repo(_server, _caller, _a), do: {:refused, {:bad, :op}}

  @doc """
  Whether a call is a repo act with a `then` step whose args read well (F-709): it answers at
  once, and its outcome comes as a message (`MCP.Later`). A plain read, a single act, and
  args the call would refuse answer as they always did.

      iex> alias CodingAgentFramework.Records.Extension
      iex> Extension.then?(%{"act" => "repo", "op" => "land", "then" => %{"op" => "say"}})
      true
      iex> Extension.then?(%{"act" => "repo", "op" => "land", "then" => %{"op" => 1}})
      false
      iex> Extension.then?(%{"act" => "get", "key" => "KB-2"})
      false
  """
  @spec then?(map) :: boolean
  def then?(%{"act" => @repo, "op" => op, "then" => %{}} = a)
      when is_binary(op) and op != "next_number" do
    match?(
      {:ok, [_, _]},
      with({:ok, args} <- object(a["args"], :args), do: steps({op, args}, a["then"]))
    )
  end

  def then?(_args), do: false

  # Args are an object of names; anything else is refused, not read.
  defp object(nil, _what), do: {:ok, %{}}
  defp object(%{} = args, _what), do: {:ok, args}
  defp object(_other, what), do: {:refused, {:bad, what}}

  defp steps(first, nil), do: {:ok, [first]}

  defp steps(first, %{"op" => next} = then) when is_binary(next) do
    with {:ok, args} <- object(then["args"], :then), do: {:ok, [first, {next, args}]}
  end

  defp steps(_first, _then), do: {:refused, {:bad, :then}}

  defp act(r, by, "create", a) do
    fields = %{
      kind: a["kind"],
      title: a["title"],
      body: if(is_binary(a["body"]), do: a["body"]),
      project: a["project"],
      priority: a["priority"],
      type: a["type"],
      asked: a["asked"] == true
    }

    with {:ok, rec} <- Records.create(r, by, fields) do
      marked =
        if a["asked"] == true,
          do: if(rec.marked, do: "; request marked", else: "; no open request")

      {:ok, line(rec) <> (marked || "")}
    end
  end

  defp act(r, _by, "get", a) do
    with {:ok, %{record: rec, form: form, links: links, link_counts: counts} = got} <-
           Records.get(r, a["key"] || "") do
      head = line(rec) <> if(form == :alias, do: " (as #{a["key"]})", else: "")
      made = "by #{rec.created_by}, #{age(rec.created_at)}" <> project(rec)

      # Each type's links, then `<shown> of <count>` where more are linked than shown.
      links =
        links
        |> Enum.group_by(&{&1.type, &1.direction})
        |> Enum.sort_by(fn {{type, dir}, _} -> {type, dir == :in} end)
        |> Enum.flat_map(fn {{t, d} = group, shown} ->
          lines =
            Enum.map(shown, fn %{record: o} ->
              "#{if d == :in, do: "in "}#{t} #{line(o)}#{if o.deleted_at, do: " broken"}"
            end)

          more = counts[group] - length(shown)

          lines ++
            if(more > 0,
              do: ["#{if d == :in, do: "in "}#{t}: #{length(shown)} of #{counts[group]}"],
              else: []
            )
        end)

      body = if a["body"] == true and rec.body, do: ["", rec.body], else: []
      {:ok, Enum.join([head, made | links] ++ seen(got, a) ++ body, "\n")}
    end
  end

  defp act(r, _by, "list", a) do
    filter = %{
      kind: a["kind"],
      status: a["status"],
      type: a["type"],
      project: a["project"],
      linked: linked(a["linked"]),
      after: a["after"],
      limit: a["limit"]
    }

    with {:ok, found} <- Records.list(r, filter), do: {:ok, lines(found, false, a)}
  end

  defp act(r, _by, "search", a) do
    filter = %{kind: a["kind"], after: a["after"], limit: a["limit"]}
    with {:ok, found} <- Records.search(r, a["text"], filter), do: {:ok, lines(found, true, a)}
  end

  defp act(r, by, "link", a) do
    at = for {name, field} <- [{"before", :before}, {"last", :last}], v = a[name], do: {field, v}

    with {:ok, done} <- Records.link(r, by, a["from"] || "", a["type"], a["to"] || "", at) do
      {:ok,
       "[[#{a["from"]}]] #{a["type"]} [[#{a["to"]}]]#{if done == :already, do: " (already)"}"}
    end
  end

  defp act(r, by, "unlink", a) do
    with {:ok, done} <- Records.unlink(r, by, a["from"] || "", a["type"], a["to"] || ""),
         do: {:ok, Atom.to_string(done)}
  end

  defp act(r, by, "move", a) do
    change = %{to: a["status"], reason: a["reason"], priority: a["priority"], type: a["type"]}
    with {:ok, rec} <- Records.move(r, by, a["key"] || "", change), do: {:ok, line(rec)}
  end

  defp act(r, by, "edit", a) do
    change = for {n, f} <- @fields, f in [:title, :body, :reason], v = a[n], into: %{}, do: {f, v}
    with {:ok, rec} <- Records.edit(r, by, a["key"] || "", change), do: {:ok, line(rec)}
  end

  defp act(r, by, "place", a) do
    change =
      for {n, f} <- @fields, f in ~w(before last release reason)a, v = a[n], into: %{}, do: {f, v}

    with {:ok, done} <- Records.place(r, by, a["container"] || "", a["member"] || "", change),
         do: {:ok, Atom.to_string(done)}
  end

  defp act(r, _by, "changes", a) do
    {since, limit} = {a["after"] || 0, a["limit"] || @page}

    with {:ok, project} <- project_of(a),
         true <- (is_integer(since) and since >= 0) or {:refused, {:bad, :after}},
         true <- limit in 1..@page or {:refused, {:bad, :limit}},
         {:ok, %{facts: facts, next: next, more: more}} <-
           Records.changes(r, project, since: since, limit: limit) do
      last = "after: #{next}" <> if(more, do: ", more", else: "")
      {:ok, Enum.join(Enum.map(facts, &change/1) ++ [last], "\n")}
    end
  end

  defp act(r, by, "plan", a) do
    with {:ok, project} <- project_of(a),
         {:ok, steps} <- plan_steps(a["steps"]),
         plan = %{key: a["key"], project: project, seen: a["seen"], steps: steps},
         {:ok, done} <- Records.plan(r, by, plan) do
      {first, last} = done.facts || {1, 0}

      # `seen` stays before the plan's own facts when its project has others the caller never read.
      head =
        if(done.again, do: "applied before", else: "applied") <>
          "; facts: #{last - first + 1}; seen: #{done.seen}" <>
          if(last > done.seen, do: ", others wrote since: read changes", else: "")

      {:ok, Enum.join([head | for({ref, key} <- done.refs, do: "#{ref}: [[#{key}]]")], "\n")}
    end
  end

  defp act(r, by, "mark", a) do
    with {:ok, %{record: key}} <- Records.mark(r, by, %{key: a["key"], reason: a["reason"]}),
         do: {:ok, "marked: #{key || "none"}"}
  end

  # A project left out is refused: neither "none" nor "all" is a guess to make for a caller.
  defp project_of(%{"project" => ""}), do: {:ok, nil}
  defp project_of(%{"project" => "*"}), do: {:ok, :all}
  defp project_of(%{"project" => p}) when is_binary(p), do: {:ok, p}
  defp project_of(_a), do: {:refused, {:bad, :project}}

  # The library's steps. What is no list of objects is the library's to refuse.
  defp plan_steps(steps) when is_list(steps) do
    steps
    |> Enum.with_index()
    |> Enum.reduce_while([], fn {step, i}, done ->
      case plan_step(step) do
        {:refused, reason} -> {:halt, {:refused, {:step, i, reason}}}
        step -> {:cont, [step | done]}
      end
    end)
    |> then(&if is_list(&1), do: {:ok, Enum.reverse(&1)}, else: &1)
  end

  defp plan_steps(other), do: {:ok, other}

  defp plan_step(%{"act" => act} = step) do
    # A move says `status`, as the single act does, for the library's `to`.
    names =
      if act == "move", do: @fields |> Map.delete("to") |> Map.put("status", :to), else: @fields

    case Enum.find(Map.keys(step), &(not is_map_key(names, &1))) do
      nil -> Map.new(step, fn {name, value} -> {names[name], step_value(name, value)} end)
      name -> {:refused, {:bad, name}}
    end
  end

  defp plan_step(%{}), do: {:refused, {:bad, :act}}
  defp plan_step(other), do: other

  defp step_value(name, %{"ref" => ref} = v) when name in @keys and map_size(v) == 1,
    do: %{ref: ref}

  # No project, as in the plan itself.
  defp step_value("project", ""), do: nil
  defp step_value(_name, value), do: value

  # One fact as a line. A word it does not know is shown as it is, with its record.
  defp change(f) do
    key = "[[#{f.key}]]"

    what =
      case f do
        %{fact: "moved"} ->
          "moved #{key} #{f.from_status} -> #{f.to_status}"

        %{fact: "created", to_status: s} when s != nil ->
          "created #{key} (#{s})"

        %{fact: "prioritized"} ->
          "prioritized #{key} p#{f.priority}"

        %{fact: w} when w in ~w(linked unlinked) ->
          "#{w} #{key} #{f.type} [[#{f.other}]]#{before(f)}"

        %{fact: "placed"} ->
          "placed #{key} in [[#{f.other}]]#{before(f) || " last"}"

        %{fact: "released"} ->
          "released #{key} in [[#{f.other}]]"

        %{fact: word} ->
          "#{word} #{key}"
      end

    "#{what} by #{f.by}, #{age(f.at)}" <> if(f.reason, do: ": #{short(f.reason)}", else: "")
  end

  defp before(%{before: nil}), do: nil
  defp before(%{before: key}), do: " before [[#{key}]]"

  # A reason is one line here, however it was written.
  defp short(text) do
    text = text |> String.split() |> Enum.join(" ")
    if String.length(text) > 200, do: String.slice(text, 0, 199) <> "…", else: text
  end

  @doc """
  A record as one line: `[[KEY]] title`, and its status, priority, type or tombstone when set.
  """
  @spec line(map) :: String.t()
  def line(rec) do
    type = Map.get(rec, :type)

    marks =
      if rec.deleted_at,
        do: ["deleted"],
        else:
          Enum.reject(
            [rec.status, rec.priority && "p#{rec.priority}", type && "type #{type}"],
            &is_nil/1
          )

    "[[#{rec.key}]] #{rec.title}" <> if(marks == [], do: "", else: " (#{Enum.join(marks, ", ")})")
  end

  defp lines(%{records: recs, count: count, cursor: cursor} = found, search?, a) do
    rows =
      Enum.flat_map(recs, fn rec ->
        match = if search? and rec.match, do: ["  > " <> rec.match], else: []
        [line(rec) | match]
      end)

    more = if cursor, do: ["#{length(recs)} of #{count}; after: #{cursor}"], else: []
    Enum.join(rows ++ more ++ seen(found, a), "\n")
  end

  defp seen(%{seen: id}, %{"seen" => true}), do: ["seen: #{id}"]
  defp seen(_found, _a), do: []

  defp linked(%{"key" => k, "type" => t} = l),
    do: %{key: k, type: t, direction: Map.get(l, "direction", "out")}

  defp linked(nil), do: nil
  defp linked(_), do: :bad

  defp project(%{project: nil}), do: ""
  defp project(%{project: p}), do: ", project #{p}"

  # An age, never an epoch (F-428).
  defp age(ms) do
    s = div(max(System.os_time(:millisecond) - ms, 0), 1000)

    cond do
      s < 60 -> "#{s}s ago"
      s < 3600 -> "#{div(s, 60)}m ago"
      s < 86_400 -> "#{div(s, 3600)}h ago"
      true -> "#{div(s, 86_400)}d ago"
    end
  end
end
