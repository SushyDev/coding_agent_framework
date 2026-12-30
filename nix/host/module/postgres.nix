# The caf user's own PostgreSQL server: its config files and the script its unit runs. Both
# platforms' units run the same script as the user. The server listens on a Unix socket under
# the user's home and on no TCP address. The user is its superuser, by peer authentication; a role
# that a test makes logs in with its password.
#
# It is not the host's `services.postgresql`: a host runs one of those, and the host's own user
# may already run it for something else.
{ fpkgs, lib, cfg }:

let
  # The framework's user: fixed, since the framework reaches a pool host as `caf` (F-380).
  user = "caf";
  pg = cfg.postgres;

  # What the module sets itself and the settings may not name: they would open TCP, move the
  # socket, the data or the auth rules, or read another file in.
  fixedKeys = [
    "listen_addresses"
    "unix_socket_directories"
    "unix_socket_group"
    "unix_socket_permissions"
    "hba_file"
    "ident_file"
    "data_directory"
    "config_file"
    "include"
    "include_dir"
    "include_if_exists"
  ];

  value =
    v:
    if builtins.isBool v then
      (if v then "on" else "off")
    else if builtins.isString v then
      "'${lib.replaceStrings [ "'" ] [ "''" ] v}'"
    else
      toString v;

  hba = fpkgs.writeText "caf-postgres-hba.conf" ''
    # Written by the caf-host module, for the Unix socket alone: the user by its uid, and any other
    # role, which a test makes to see what such a role may do, by its password.
    local all ${user} peer
    local all all scram-sha-256
  '';

  ident = fpkgs.writeText "caf-postgres-ident.conf" ''
    # Written by the caf-host module: no user maps.
  '';

  fixed = {
    listen_addresses = "";
    unix_socket_directories = pg.socketDir;
    unix_socket_permissions = "0700";
    hba_file = "${hba}";
    ident_file = "${ident}";
  };

  conf = fpkgs.writeText "caf-postgres.conf" (
    "# Written by the caf-host module.\n"
    + lib.concatStrings (
      lib.mapAttrsToList (k: v: "${k} = ${value v}\n") (pg.settings // fixed)
    )
  );

  bin = lib.getBin pg.package;
in
{
  inherit fixedKeys conf hba;

  # `/etc/caf-host/postgres` (F-372): one line a job's run reads to reach the server, the socket's
  # directory, the port its socket file is named for, and the server's own psql, by tabs.
  published = "${pg.socketDir}\t${toString (pg.settings.port or 5432)}\t${bin}/bin/psql\n";

  # Makes the directories, runs initdb into a new directory on the first start (and moves it into
  # place only when it is whole), then becomes the server. A data directory that exists without
  # PG_VERSION is refused rather than written over.
  start = fpkgs.writeShellScript "caf-postgres-start" ''
    set -euo pipefail
    umask 077
    export PATH=${lib.makeBinPath [ fpkgs.coreutils ]}
    data=${lib.escapeShellArg pg.dataDir}
    socket=${lib.escapeShellArg pg.socketDir}
    install -d -m 0700 "$socket" "$(dirname "$data")"
    if [ ! -e "$data/PG_VERSION" ]; then
      if [ -e "$data" ]; then
        echo "caf-postgres: $data exists but holds no PG_VERSION; refusing to initdb over it" >&2
        exit 1
      fi
      rm -rf "$data.initdb"
      ${bin}/bin/initdb --pgdata="$data.initdb" --username=${lib.escapeShellArg user} \
        --auth=peer --encoding=UTF8 --no-locale
      mv "$data.initdb" "$data"
    fi
    exec ${bin}/bin/postgres -D "$data" -c config_file=${conf}
  '';
}
