defmodule CodingAgentFramework.ScopeStandIn do
  @moduledoc """
  A stand-in for a host's `systemd-run` and `systemctl` (F-1016), for a test of a scoped host that
  needs no user systemd. Its `systemd-run` writes its own options down (`options/1`), then runs the
  command. Its `systemctl` reads every unit as not loaded. While `left/1`'s file is there, it reads
  a unit as loaded and still ending. It writes down each unit it was asked about (`reads/1`). Asked for
  weights, it prints `raised/1`'s file, and it writes down each `set-property` (`sets/1`; F-1004).

      programs = ScopeStandIn.programs(dir)
      File.write!(ScopeStandIn.left(dir), "")
  """

  import CodingAgentFramework.TestHost

  alias CodingAgentFramework.Host

  @doc "The programs of a scoped host `test` whose two systemd programs are stand-ins in `dir`."
  def programs(dir),
    do:
      programs(Host.local("test", program!(:kill), scope: :systemd_user), %{
        systemd_run: systemd_run(dir),
        systemctl: systemctl(dir)
      })

  @doc "The file that makes every unit read as loaded and still ending."
  def left(dir), do: Path.join(dir, "scope-left")

  @doc "The file with what `systemctl show --property=Id,CPUWeight` prints; with none, nothing."
  def raised(dir), do: Path.join(dir, "scope-raised")

  @doc "The words of each `systemctl set-property`, in order, each one line."
  def sets(dir), do: lines(dir, "scope-sets")

  @doc "The options of each `systemd-run`, in order, each a list of words."
  def options(dir), do: for(line <- lines(dir, "scope-options"), do: String.split(line, " "))

  @doc "The unit of each read by `systemctl`, in order."
  def reads(dir), do: lines(dir, "scope-reads")

  @doc "The path of the stand-in `systemctl`, written in `dir`."
  def systemctl(dir) do
    write!(dir, "systemctl", """
    case "$*" in
      *Id,CPUWeight*) [ ! -e "#{raised(dir)}" ] || exec #{program!(:cat)} "#{raised(dir)}"; exit 0 ;;
      *set-property*) echo "$*" >> "#{dir}/scope-sets"; exit 0 ;;
    esac
    for unit; do :; done
    echo "$unit" >> "#{dir}/scope-reads"
    [ -e "#{left(dir)}" ] || { echo not-found; exit 0; }
    case "$*" in *LoadState*) echo loaded ;; *ActiveState*) echo inactive ;; *) echo ;; esac
    """)
  end

  defp systemd_run(dir) do
    write!(dir, "systemd-run", """
    o=
    while [ "${1#--}" != "$1" ]; do o="$o${o:+ }$1"; shift; done
    echo "$o" >> "#{dir}/scope-options"
    exec "$@"
    """)
  end

  defp write!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path <> ".new", "#!#{program!(:sh)}\n" <> body)
    File.chmod!(path <> ".new", 0o755)
    # A second write in one test must not touch a program that still runs.
    File.rename!(path <> ".new", path)
    path
  end

  defp lines(dir, name) do
    case File.read(Path.join(dir, name)) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end
end
