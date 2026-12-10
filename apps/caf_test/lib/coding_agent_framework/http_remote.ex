defmodule CodingAgentFramework.HttpRemote do
  @moduledoc """
  A bare repository served over git's dumb http on 127.0.0.1, behind basic auth, as an https
  remote is (F-551, F-553). A request without the user `caf` and the password `secret` is
  answered 401, which makes git ask its credential helper. Only the files of the repository at
  `/org/repo.git/…` are served.

      server = start_supervised!(HttpRemote.child_spec(bare))
      url = HttpRemote.url(server)
      env = HttpRemote.env(dir, url, HttpRemote.credential())
  """
  @behaviour Plug
  import Plug.Conn

  import CodingAgentFramework.TestHost, only: [program!: 1]

  @user "caf"
  @password "secret"

  @doc """
  The child spec of a server of the bare repository `root`, on a free port. Runs
  `update-server-info` in it first, which dumb http needs; run it again after a push there.
  """
  def child_spec(root) do
    info!(root)
    auth = "Basic " <> Base.encode64(@user <> ":" <> @password)
    plug = {__MODULE__, %{root: root, auth: auth}}
    {Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
  end

  @doc "Brings the server's file list up to date with the bare repository `root`."
  def info!(root) do
    # An empty environment, so no variable of the test's own reaches the repository.
    {_, 0} = System.cmd(program!(:env), ["-i", program!(:git), "-C", root, "update-server-info"])
    :ok
  end

  @doc "The repository's URL on the running `server`."
  def url(server) do
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}/org/repo.git"
  end

  @doc "What a credential helper prints for the server's user."
  def credential, do: "username=#{@user}\\npassword=#{@password}"

  @doc """
  A project's environment that reaches `url`, in the tool home's form: `dir` is its `HOME`, and
  its `GIT_CONFIG_GLOBAL` names, for the remote's origin only, the credential helper `stand`. git
  finds `git-credential-stand` on the environment's `PATH`, and it prints `answer`.
  """
  def env(dir, url, answer) do
    %URI{scheme: scheme, host: host, port: port} = URI.parse(url)
    base = "#{scheme}://#{host}:#{port}"
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    helper = Path.join(bin, "git-credential-stand")
    File.write!(helper, "#!#{program!(:sh)}\n[ \"$1\" = get ] && printf '#{answer}\\n'\nexit 0\n")
    File.chmod!(helper, 0o755)
    config = Path.join(dir, "gitconfig")
    # The empty `helper` clears any helper named before, as the tool home's config does.
    File.write!(config, ~s([credential "#{base}"]\n\thelper = \n\thelper = stand\n))

    %{
      "HOME" => dir,
      "PATH" => bin <> ":" <> Path.dirname(program!(:git)),
      "GIT_CONFIG_GLOBAL" => config,
      "GIT_CONFIG_NOSYSTEM" => "1"
    }
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, %{root: root, auth: auth}) do
    if get_req_header(conn, "authorization") == [auth] do
      serve(conn, root)
    else
      conn |> put_resp_header("www-authenticate", ~s(Basic realm="git")) |> send_resp(401, "")
    end
  end

  defp serve(conn, root) do
    with ["org", "repo.git" | rest] <- conn.path_info,
         false <- ".." in rest,
         path = Path.join([root | rest]),
         true <- File.regular?(path) do
      send_file(conn, 200, path)
    else
      _ -> send_resp(conn, 404, "")
    end
  end
end
