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
  one line of the body. No answer carries a linked record's body, a history or an id. A refusal
  is the part's own, one line.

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

  @acts ~w(create get list link unlink move search mark)
  # The acts on a records repo the app configures (F-492), served by that repo's own process.
  @repo "repo"

  @description """
  Records: features (FEAT-n), knowledge articles (KB-n), proofs (PRF-n), releases (REL-n), and \
  typed links between them. Write a record in chat as [[KEY]], never its title. \
  An operator's request is a feature: create one with asked: true, or mark it. \
  A feature may have a type, when the instance declares types. \
  act: create (kind, title; body, project, priority, type, asked) | get (key; body: true) | \
  list (kind, status, type, project, linked {key, type, direction in|out}, after, limit) | \
  link, unlink (from, type, to; type contains|proves|relates|blocks|supersedes|split_from) | \
  move (key; status and reason, priority, or type) | search (text; kind, after) | \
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
    with {:ok, %{record: rec, form: form, links: links, link_counts: counts}} <-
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
      {:ok, Enum.join([head, made | links] ++ body, "\n")}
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

    with {:ok, found} <- Records.list(r, filter), do: {:ok, lines(found, false)}
  end

  defp act(r, _by, "search", a) do
    filter = %{kind: a["kind"], after: a["after"], limit: a["limit"]}
    with {:ok, found} <- Records.search(r, a["text"], filter), do: {:ok, lines(found, true)}
  end

  defp act(r, by, "link", a) do
    with {:ok, done} <- Records.link(r, by, a["from"] || "", a["type"], a["to"] || "") do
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

  defp act(r, by, "mark", a) do
    with {:ok, %{record: key}} <- Records.mark(r, by, %{key: a["key"], reason: a["reason"]}),
         do: {:ok, "marked: #{key || "none"}"}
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

  defp lines(%{records: recs, count: count, cursor: cursor}, search?) do
    rows =
      Enum.flat_map(recs, fn rec ->
        match = if search? and rec.match, do: ["  > " <> rec.match], else: []
        [line(rec) | match]
      end)

    more = if cursor, do: ["#{length(recs)} of #{count}; after: #{cursor}"], else: []
    Enum.join(rows ++ more, "\n")
  end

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
