defmodule CodingAgentFramework.Intake.Plug do
  @moduledoc """
  The HTTP endpoint of `CodingAgentFramework.Intake`. Options: `intake:` (the `Intake`, by pid
  or by the name the embedding app gave it) and `secret:` (the instance's secret, given by the
  embedding app, or a function that answers `{:ok, which}` or `:refused` for a given one, as
  `Intake.Secrets.checker/2` makes it), and optionally `refused:` (an `Intake.RefusedPosts`,
  which counts the posts refused for their secret). See `CodingAgentFramework.Intake` for how
  the embedding app serves it.

  It answers only `POST /hooks/<account>` and `POST /hooks/<account>/waiter` from 127.0.0.1
  with the secret in `x-caf-secret`, compared in constant time. Anything else is refused with a
  status and writes no row: 404 for another path, 405 for another method, 403 from another
  address, 401 for a wrong secret, 503 when the `Intake` does not answer. A stored event gets
  200 with an empty body; a held `PermissionRequest`, `PreToolUse`, `PostToolUse`, `SessionStart` or
  `Stop` gets its decision, or an empty body at its deadline or at a stop's drain
  (`Intake.drain/2`), whose write it confirms with `Intake.drained/3`. A `PreToolUse` deny that
  the app's callback gave before the deadline is kept here too (F-851). So it still goes out
  when the `Intake` is held past this plug's own bound, or stops, though no row says so yet.

  An `Intake` with `closed: true` marks a `PreToolUse`'s hold: then an end with no decision is 503,
  never an empty 200, so the hook on a node knows it has no answer yet and asks again.

  A waiter (`Intake.waiter_hook/5`) gets 200 at once and a chunked response: a newline every
  `beat` ms, and one at once on `{ref, :beat}`, then its text as the last chunk, or nothing
  more at its deadline. A failed write ends the hold (`Intake.closed/3`): Bandit tells a
  handler that its connection closed only when it writes (F-121). A body that names no session
  gets 400.

      iex> plug = CodingAgentFramework.Intake.Plug
      iex> opts = plug.init(intake: self(), secret: "s3")
      iex> conn = Plug.Test.conn(:get, "/hooks/work") |> plug.call(opts)
      iex> conn.status
      405
  """

  @behaviour Plug

  import Plug.Conn

  alias CodingAgentFramework.Intake
  alias CodingAgentFramework.Intake.{RefusedPosts, Secrets}

  @header "x-caf-secret"
  @account ~r/\A[a-z0-9][a-z0-9_-]{0,31}\z/
  # Bodies past this are not hook inputs the framework reads; they are refused, not cut.
  @max_body 8_000_000

  @impl true
  def init(opts) do
    # Kept behind a function, so a crash report or `inspect` of the options never shows it.
    secret = checker(Keyword.fetch!(opts, :secret))
    %{intake: Keyword.fetch!(opts, :intake), secret: secret, refused: opts[:refused]}
  end

  defp checker(check) when is_function(check, 1), do: check
  defp checker(secret) when is_binary(secret), do: Secrets.checker(Secrets.new(secret))

  @impl true
  def call(conn, opts) do
    given = get_req_header(conn, @header)
    conn = delete_req_header(conn, @header)

    with {:path, {account, kind}} <- {:path, route(conn.path_info)},
         {:method, "POST"} <- {:method, conn.method},
         {:account, true} <- {:account, account =~ @account},
         {:from, {127, 0, 0, 1}} <- {:from, conn.remote_ip},
         {:secret, {:ok, which}} <- {:secret, check(given, opts.secret)},
         {:ok, body, conn} <- read_body(conn, length: @max_body) do
      if kind == :waiter,
        do: waiter(conn, opts.intake, account, body, which),
        else: post(conn, opts.intake, account, body, which)
    else
      {:path, _} -> send_resp(conn, 404, "")
      {:account, _} -> send_resp(conn, 404, "")
      {:method, _} -> send_resp(conn, 405, "")
      {:from, _} -> send_resp(conn, 403, "")
      {:secret, _} -> refused(conn, opts.refused)
      {:more, _, conn} -> send_resp(conn, 413, "")
      {:error, _} -> send_resp(conn, 400, "")
    end
  end

  defp route(["hooks", account]), do: {account, :event}
  defp route(["hooks", account, "waiter"]), do: {account, :waiter}
  defp route(_), do: nil

  defp check([given], check), do: check.(given)
  defp check(_, _), do: :refused

  # The body is unread, so the path's account is all it knows of who posted.
  defp refused(conn, counts) do
    {account, _kind} = route(conn.path_info)
    if counts, do: RefusedPosts.add(counts, account, System.os_time(:millisecond))
    send_resp(conn, 401, "")
  end

  defp post(conn, intake, account, body, which) do
    case Intake.post(intake, account, body, secret: which) do
      {:ok, {:closed, held}} -> answer(conn, intake, {:ok, held}, 503)
      answer -> answer(conn, intake, answer, 200)
    end
  end

  # `none` is the status of a held request's end with no decision.
  defp answer(conn, intake, answer, none) do
    case answer do
      # `:owed` and `:passed` (F-805): the row waits for a busy store, and the response does
      # not.
      {:ok, stored} when stored in [:stored, :seen, :not_read, :owed, :passed] ->
        send_resp(conn, 200, "")

      # `wait` is past the hold's own deadline, in case the `Intake` stops answering.
      {:ok, {:held, id, ref, wait}} ->
        hold(conn, intake, id, ref, wait, none)

      {:ok, {:waiting, ref, wait}} ->
        waiting(conn, intake, ref, wait, none)

      {:ok, {:decided, body}} ->
        decision(conn, body)

      _ ->
        send_resp(conn, 503, "")
    end
  end

  defp decision(conn, body),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, body)

  defp hold(conn, intake, id, ref, wait, none) do
    mon = Process.monitor(GenServer.whereis(intake) || self())
    held(conn, intake, id, ref, mon, System.monotonic_time(:millisecond) + wait, {none, nil})
  end

  # `kept` is a deny the callback's own process sent before the hold's deadline (F-851,
  # `HoldBusy.tla`'s Answers). This bound and the `Intake`'s end send it, so a step that holds
  # the `Intake` past this bound never turns a deny into an empty response.
  defp held(conn, intake, id, ref, mon, until, {none, kept}) do
    receive do
      {^ref, {:decision, body}} ->
        # Spec actions AnswerWritten and DecisionHanded: the decision is the response, and the
        # request closes; then the row is marked. A deny given in time goes before the `ask` that
        # the deadline makes of an allow once, should the two cross (F-1001).
        conn = decision(conn, kept || body)
        if kept, do: Intake.unsent(intake, id, ref)
        Intake.written(intake, id, ref)
        conn

      {^ref, {:kept, body}} ->
        held(conn, intake, id, ref, mon, until, {none, body})

      # The `Intake` ended the hold with no decision, and its row says so: a kept deny stays
      # unsent.
      {^ref, :release} ->
        send_resp(conn, none, "")

      # Spec action Drains (F-335): a stop's pass, then the `Intake` is told it is written, and
      # the row says passed. A write that fails ends this process, and the row settles lost.
      {^ref, :drain} ->
        conn = send_resp(conn, 200, "")
        Intake.drained(intake, id, ref)
        conn

      # The `Intake` stopped: its next start marks this row lost, and a kept deny still goes
      # (`HoldBusy.tla`'s Lose with `down`).
      {:DOWN, ^mon, :process, _, _} ->
        if kept, do: decision(conn, kept), else: send_resp(conn, none, "")
    after
      max(until - System.monotonic_time(:millisecond), 0) ->
        # `HoldBusy.tla`'s PlugBound: a step holds the `Intake` past the hold's deadline, so
        # this bound ends the request, with the kept deny when there is one. Its row is marked
        # as after any decision, once the `Intake` reads the mark. An `ask` that the `Intake` still
        # sends goes to nobody, so it is told (`AllowOnce.tla`'s ClosedFirst).
        conn = if kept, do: decision(conn, kept), else: send_resp(conn, none, "")
        Intake.unsent(intake, id, ref)
        if kept, do: Intake.written(intake, id, ref)
        conn
    end
  end

  # F-805: a tool call's post whose row waits for a busy store. The `Intake` tells it the hold
  # once the row is written, or the empty response at the hold's deadline.
  defp waiting(conn, intake, ref, wait, none) do
    mon = Process.monitor(GenServer.whereis(intake) || self())

    receive do
      {^ref, {:held, id, wait}} ->
        Process.demonitor(mon, [:flush])
        hold(conn, intake, id, ref, wait, none)

      {^ref, {:decided, body}} ->
        decision(conn, body)

      {^ref, :release} ->
        send_resp(conn, none, "")

      {:DOWN, ^mon, :process, _, _} ->
        send_resp(conn, none, "")
    after
      wait -> send_resp(conn, none, "")
    end
  end

  defp waiter(conn, intake, account, body, which) do
    case Intake.wait(intake, account, body, secret: which) do
      {:ok, {:waiting, key, ref, wait, beat}} ->
        mon = Process.monitor(GenServer.whereis(intake) || self())
        conn = conn |> put_resp_content_type("text/plain") |> send_chunked(200)
        until = System.monotonic_time(:millisecond) + wait
        beats(conn, %{intake: intake, key: key, ref: ref, mon: mon, beat: beat, until: until})

      {:refused, _} ->
        send_resp(conn, 400, "")

      _ ->
        send_resp(conn, 503, "")
    end
  end

  defp beats(conn, w) do
    %{ref: ref, mon: mon} = w
    left = w.until - System.monotonic_time(:millisecond)

    receive do
      {^ref, {:decision, text}} ->
        # Spec actions TextWritten and TextMarked: the text is the last chunk; then Intake is
        # told whether its write succeeded.
        case chunk(conn, text) do
          {:ok, conn} ->
            Intake.written(w.intake, w.key, ref)
            conn

          {:error, _} ->
            Intake.closed(w.intake, w.key, ref)
            conn
        end

      {^ref, :release} ->
        conn

      {^ref, :beat} ->
        beat(conn, w)

      # The `Intake` stopped: the hold is gone with it.
      {:DOWN, ^mon, :process, _, _} ->
        conn
    after
      max(min(w.beat, left), 0) -> if left <= 0, do: conn, else: beat(conn, w)
    end
  end

  # A heartbeat. Its failure is how a connection that closed is found.
  defp beat(conn, w) do
    case chunk(conn, "\n") do
      {:ok, conn} ->
        beats(conn, w)

      {:error, _} ->
        Intake.closed(w.intake, w.key, w.ref)
        conn
    end
  end
end
