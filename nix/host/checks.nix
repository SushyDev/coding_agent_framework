# The checks `nix flake check ./nix/host` runs. Most compare two evaluations and pass or throw
# at evaluation; the sample builds and the revision file are built. `linux` is false on a Mac,
# where the NixOS sample is evaluated but not built.
{ nixpkgs, pkgs, samples, linux }:

let
  inherit (pkgs) lib;

  off = { services.caf-host.enable = lib.mkForce false; };
  nixosOn = samples.nixos { };
  nixosOff = samples.nixos off;
  darwinOn = samples.darwin { };
  darwinOff = samples.darwin off;

  # A check that holds at evaluation: an empty output, or a throw that names what failed.
  holds =
    name: ok: message:
    if ok then pkgs.runCommand "caf-host-${name}" { } "touch $out" else throw "caf-host ${name}: ${message}";

  outPaths = map (p: builtins.unsafeDiscardStringContext p.outPath);
  added = on: off: lib.subtractLists off on;

  sameSystemPackages =
    on: off: outPaths on.config.environment.systemPackages == outPaths off.config.environment.systemPackages;

  # What turning the module on adds to each set (users, groups, /etc files, units) and what it
  # changes there. Everything added must be its own; the only changes allowed are the shared
  # lists every module adds its entries to. An /etc file is compared by its content, so a change
  # to another user's shell init (/etc/bashrc, /etc/zshenv) or to sshd's config is caught.
  str = x: builtins.unsafeDiscardStringContext (builtins.toJSON x);
  kinds = {
    users = { path = [ "users" "users" ]; print = str; };
    groups = { path = [ "users" "groups" ]; print = str; };
    etc = { path = [ "environment" "etc" ]; print = e: str [ "${e.source}" (e.mode or null) e.enable ]; };
    units = { path = [ "systemd" "units" ]; print = u: str "${u.unit}"; };
    daemons = { path = [ "launchd" "daemons" ]; print = d: str d.serviceConfig; };
  };
  diff =
    on: off: kind:
    let
      inherit (kinds.${kind}) path print;
      a = lib.getAttrFromPath path on.config;
      b = lib.getAttrFromPath path off.config;
    in
    {
      added = added (lib.attrNames a) (lib.attrNames b);
      changed = lib.filter (n: a ? ${n} && print a.${n} != print b.${n}) (lib.attrNames b);
    };

  nixosDiff = {
    users = { added = [ "caf" ]; changed = [ ]; };
    groups = { added = [ "caf" ]; changed = [ ]; };
    etc = {
      added = [ "caf-host/locale" "caf-host/postgres" "caf-host/programs" "caf-host/revision" "profiles/per-user/caf" "ssh/authorized_keys.d/caf" ];
      # The directory of every unit (each is compared under `units`) and the directory of every
      # module's tmpfiles rules, which the caf user's lines join.
      changed = [ "systemd/system" "tmpfiles.d" ];
    };
    units = {
      added = [ "caf-postgres.service" "caf-wireguard.service" "user-450.slice" ];
      # The unit that sets linger lists every user with linger on; the one that applies tmpfiles
      # rules at activation names their directory.
      changed = [ "linger-users.service" "systemd-tmpfiles-resetup.service" ];
    };
  };
  darwinDiff = {
    users = { added = [ "caf" ]; changed = [ ]; };
    groups = { added = [ "caf" ]; changed = [ ]; };
    etc = {
      added = [ "caf-host/locale" "caf-host/postgres" "caf-host/programs" "caf-host/revision" "profiles/per-user/caf" "ssh/nix_authorized_keys.d/caf" ];
      changed = [ ];
    };
    daemons = {
      added = [ "caf-postgres" "caf-wireguard" ];
      # The daemon that runs the activation script at boot, which now makes the caf user.
      changed = [ "activate-system" ];
    };
  };
  gainsOnly =
    on: off: expected:
    let
      actual = lib.mapAttrs (kind: _: diff on off kind) expected;
    in
    {
      ok = actual == expected;
      message = "expected ${builtins.toJSON expected}, got ${builtins.toJSON actual}";
    };

  # A configuration the module must refuse at evaluation, whatever the reason it names.
  refused =
    system: change:
    !(builtins.tryEval (builtins.unsafeDiscardStringContext (system change).config.system.build.toplevel.drvPath)).success;
  keyChanges = {
    nixPath.services.caf-host.wireguard.privateKeyFile = lib.mkForce ./sample/framework.pub;
    storePath.services.caf-host.wireguard.privateKeyFile = lib.mkForce "${pkgs.writeText "key" "x"}";
    literalKey.services.caf-host.wireguard.privateKeyFile = lib.mkForce "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=";
    noKey.services.caf-host.wireguard.privateKeyFile = lib.mkForce null;
    peerLiteralKey.services.caf-host.wireguard.peers = lib.mkForce [
      {
        publicKey = "PLACEHOLDERplaceholderPLACEHOLDERplacehold0=";
        allowedIPs = [ "10.70.0.1/32" ];
        presharedKey = "yAnz5TF+lXXJte14tji3zlMNq+hd2rYUIgJBgB3fBmk=";
      }
    ];
  };
  notRefused = system: lib.attrNames (lib.filterAttrs (_: change: !refused system change) keyChanges);

  # The wg-quick config the unit runs names the key files and holds no key.
  keyless =
    system: isDarwin: command:
    let
      files = import ./module/files.nix {
        inherit lib isDarwin;
        fpkgs = nixpkgs.legacyPackages.${system.config.nixpkgs.hostPlatform.system};
        cfg = system.config.services.caf-host;
        # Only the wg-quick config is read here.
        systemPrograms = { };
      };
      inherit (files.wgConf) text;
    in
    lib.hasInfix (builtins.unsafeDiscardStringContext "${files.wgConf}/caf0.conf") (builtins.unsafeDiscardStringContext command)
    && !(lib.hasInfix "PrivateKey" text)
    && !(lib.hasInfix "PresharedKey" text)
    && lib.hasInfix "private-key /var/lib/caf-secrets/wireguard.key" text
    && lib.hasInfix "preshared-key /var/lib/caf-secrets/wireguard.psk" text;
  nixosKeyless = keyless nixosOn false nixosOn.config.systemd.services.caf-wireguard.serviceConfig.ExecStart;
  darwinKeyless = keyless darwinOn true (
    lib.concatStringsSep " " darwinOn.config.launchd.daemons.caf-wireguard.serviceConfig.ProgramArguments
  );

  darwinRevision = darwinOn.config.environment.etc."caf-host/revision".text;

  # F-375: the locale placement reads, the one the user's shell init sets.
  localeHolds =
    system: system.config.environment.etc."caf-host/locale".text == "C.UTF-8\n";

  # The PostgreSQL server: its unit comes only with its option, listens on nothing but its
  # socket, and keeps its directories under the home. Each entry is a reason it fails, or null.
  pgChanges = home: {
    noPackage.services.caf-host.postgres.package = lib.mkForce null;
    dataOutside.services.caf-host.postgres.dataDir = lib.mkForce "/var/lib/postgresql";
    socketOutside.services.caf-host.postgres.socketDir = lib.mkForce "/tmp";
    socketDotDot.services.caf-host.postgres.socketDir = lib.mkForce "${home}/../run";
    socketTooLong.services.caf-host.postgres.socketDir = lib.mkForce "${home}/${lib.fixedWidthString 90 "x" ""}";
    tcpListen.services.caf-host.postgres.settings.listen_addresses = "*";
    otherSocket.services.caf-host.postgres.settings.unix_socket_directories = "/tmp";
    otherHba.services.caf-host.postgres.settings.hba_file = "/etc/pg_hba.conf";
  };
  pgOff = { services.caf-host.postgres.enable = lib.mkForce false; };
  pgProblems =
    system: on: unitPresent: unitFacts:
    let
      cfg = on.config.services.caf-host;
      pg = import ./module/postgres.nix {
        inherit lib cfg;
        fpkgs = nixpkgs.legacyPackages.${on.config.nixpkgs.hostPlatform.system};
      };
      lines = lib.splitString "\n" pg.conf.text;
      setting = k: lib.filter (lib.hasPrefix "${k} ") lines;
      plain = builtins.unsafeDiscardStringContext;
      accepted = lib.attrNames (lib.filterAttrs (_: change: !refused system change) (pgChanges cfg.home));
      under = p: lib.hasPrefix "${cfg.home}/" p;
      etc = on.config.environment.etc;
      published = etc ? "caf-host/postgres" && plain etc."caf-host/postgres".text == plain pg.published;
    in
    lib.filter (p: p != null) [
      (if unitPresent on && !unitPresent (system pgOff) && !unitPresent (system off) then null
       else "the server's unit is not there exactly when its option is on")
      (if !on.config.services.postgresql.enable then null else "the host's services.postgresql is on")
      (if setting "listen_addresses" == [ "listen_addresses = ''" ] then null else "a TCP listen setting")
      (if setting "unix_socket_directories" == [ "unix_socket_directories = '${cfg.postgres.socketDir}'" ]
          && setting "unix_socket_permissions" == [ "unix_socket_permissions = '0700'" ]
       then null else "the socket's directory or mode")
      (if lib.filter (l: l != "" && !lib.hasPrefix "#" l) (lib.splitString "\n" pg.hba.text)
          == [ "local all caf peer" "local all all scram-sha-256" ]
       then null else "auth rules other than the user's peer rule, then a password for any other role")
      (if under cfg.postgres.dataDir && under cfg.postgres.socketDir then null else "a directory outside the home")
      (if lib.hasInfix (plain "${pg.conf}") (plain pg.start.text) && lib.hasInfix "--username=caf" (plain pg.start.text)
       then null else "the start script runs another config or role")
      (if accepted == [ ] then null else "accepted ${builtins.toJSON accepted}")
      # F-372: what a job reads to reach the server, there exactly when the server is.
      (if published && !((system pgOff).config.environment.etc ? "caf-host/postgres")
          && pg.published == "${cfg.postgres.socketDir}\t5432\t${plain "${lib.getBin cfg.postgres.package}"}/bin/psql\n"
       then null else "the published socket file")
    ]
    ++ unitFacts;
  # caf's git config holds a fixed identity and nothing else (F-380): every git and job the
  # framework runs there reads it.
  gitIdentity =
    system: isDarwin:
    let
      inherit
        (import ./module/files.nix {
          inherit lib isDarwin;
          fpkgs = nixpkgs.legacyPackages.${system.config.nixpkgs.hostPlatform.system};
          cfg = system.config.services.caf-host;
          systemPrograms = { };
        })
        gitconfig
        ;
      keys = lib.filter (l: l != "" && !(lib.hasPrefix "#" l)) (lib.splitString "\n" gitconfig.text);
    in
    keys == [ "[user]" "  name = caf" "  email = caf@localhost" ];
  checkPg = name: problems: holds name (problems == [ ]) (lib.concatStringsSep "; " problems);

  # The workstation role (F-467): what it adds, its app's unit, and what it refuses. Each entry
  # of `wsProblems` is a reason it fails, or null.
  wsOn = samples.workstation { };
  wsOff = samples.workstation off;
  wsDiff = {
    # The operator's user changes by one group, `caf`, and by nothing else of its own.
    users = { added = [ "caf" ]; changed = [ "operator" ]; };
    groups = { added = [ "caf" ]; changed = [ ]; };
    etc = {
      added = [ "caf-host/locale" "caf-host/postgres" "caf-host/programs" "caf-host/revision" "profiles/per-user/caf" ];
      changed = [ "systemd/system" "tmpfiles.d" ];
    };
    units = {
      added = [ "caf-app.service" "caf-postgres.service" ];
      changed = [ "linger-users.service" "systemd-tmpfiles-resetup.service" ];
    };
  };
  wsChanges = {
    noOperator.services.caf-host.workstation.operator = lib.mkForce null;
    cafOperator.services.caf-host.workstation.operator = lib.mkForce "caf";
    undeclaredOperator.services.caf-host.workstation.operator = lib.mkForce "nobody-declared";
    noCommand.services.caf-host.workstation.app.execStart = lib.mkForce null;
    otherUser.services.caf-host.workstation.app.serviceConfig.User = "root";
    otherMask.services.caf-host.workstation.app.serviceConfig.UMask = "0002";
    otherGroups.services.caf-host.workstation.app.serviceConfig.SupplementaryGroups = [ "wheel" ];
    otherPath.services.caf-host.workstation.app.environment.PATH = "/run/current-system/sw/bin";
    otherLocale.services.caf-host.workstation.app.environment.LC_ALL = "C";
    otherLang.services.caf-host.workstation.app.environment.LANG = "C";
    otherDir.services.caf-host.workstation.app.serviceConfig.WorkingDirectory = "/";
    rootPre.services.caf-host.workstation.app.serviceConfig.ExecStartPre = "+/bin/sh -c true";
    capabilities.services.caf-host.workstation.app.serviceConfig.AmbientCapabilities = "CAP_SYS_ADMIN";
    envInUnit.services.caf-host.workstation.app.serviceConfig.Environment = "TOKEN=x";
    envFile.services.caf-host.workstation.app.serviceConfig.EnvironmentFile = "/etc/caf.env";
    dirMode.services.caf-host.workstation.app.serviceConfig.StateDirectoryMode = "0777";
    storeSecrets.services.caf-host.workstation.app.secretsFile = "/nix/store/caf-app.env";
  };
  wsProblems =
    let
      s = wsOn.config.systemd.services.caf-app;
      sc = s.serviceConfig;
      users = wsOn.config.users.users;
      accepted = lib.attrNames (lib.filterAttrs (_: change: !refused samples.workstation change) wsChanges);
      tmpfiles = wsOn.config.systemd.tmpfiles.rules;
    in
    lib.filter (p: p != null) [
      (if sc.User == "caf" && sc.Group == "caf" && sc.UMask == "0027" && sc.WorkingDirectory == "/var/lib/caf"
       then null else "the app's unit is not caf's, or its mask lets the group write")
      (if s.environment.PATH == "/etc/profiles/per-user/caf/bin" && s.environment.XDG_RUNTIME_DIR == "/run/user/450"
       then null else "the app's PATH is not caf's profile, or it has no user manager")
      (if lib.elem "user@450.service" s.after && lib.elem "caf-postgres.service" s.after
       then null else "the app does not start after caf's manager and server")
      (if users.caf.homeMode == "750" && lib.elem "d /var/lib/caf/.config 0750 caf caf -" tmpfiles
       then null else "caf's home or config is not the group's to read")
      (if users.operator.extraGroups == [ "caf" ] then null else "the operator is not in the caf group")
      (if (samples.workstation { services.caf-host.workstation.app.secretsFile = "/run/secrets/caf-app.env"; })
          .config.systemd.services.caf-app.serviceConfig.EnvironmentFile == "/run/secrets/caf-app.env"
          && !(sc ? EnvironmentFile)
       then null else "the app's secrets file is not its EnvironmentFile alone")
      (if accepted == [ ] then null else "accepted ${builtins.toJSON accepted}")
      (if !(nixosOn.config.systemd.units ? "caf-app.service") && nixosOn.config.users.users.caf.homeMode == "700"
       then null else "a pool host has the workstation's app or home mode")
      (if refused samples.darwin { services.caf-host.role = lib.mkForce "workstation"; }
       then null else "darwin accepted the workstation role")
    ];

  nixosPg =
    let
      s = nixosOn.config.systemd.services.caf-postgres.serviceConfig;
    in
    pgProblems samples.nixos nixosOn (sys: sys.config.systemd.units ? "caf-postgres.service") (
      lib.optional (!(s.User == "caf" && s.PrivateNetwork && s.ReadWritePaths == [ nixosOn.config.services.caf-host.home ]))
        "the unit is not the user's, or has a network, or writes outside the home"
    );
  darwinPg =
    let
      d = darwinOn.config.launchd.daemons.caf-postgres.serviceConfig;
      home = darwinOn.config.services.caf-host.home;
    in
    pgProblems samples.darwin darwinOn (sys: sys.config.launchd.daemons ? caf-postgres) (
      lib.optional (!(d.UserName == "caf" && d.Label == "org.caf.postgres"
        && lib.hasPrefix "${home}/" d.StandardOutPath && lib.hasPrefix "${home}/" d.StandardErrorPath))
        "the daemon is not the user's org.caf.postgres, or logs outside the home"
    );

  # The node's service (F-891, unit 6a): there with its option alone, run by the keeper, never given up
  # on, and with a stop that leaves the agents. Each entry is a reason it fails, or null.
  nodeHome = system: "${(system { }).config.services.caf-host.home}/node-home";
  nodeOf = system: change: system {
    imports = [ change ];
    services.caf-host.node = {
      enable = true;
      home = lib.mkDefault (nodeHome system);
      command = lib.mkDefault "bin/app";
      environment = { APP_ROLE = "node"; APP_NOTE = ''50% of "a\b"''; };
    };
  };
  nodeChanges = {
    homeOutside.services.caf-host.node.home = "/srv/node";
    homeDotDot = { config, ... }: { services.caf-host.node.home = "${config.services.caf-host.home}/../node"; };
    commandOutside.services.caf-host.node.command = "/bin/sh";
    twoWords.services.caf-host.node.arguments = [ "start now" ];
    otherPath.services.caf-host.node.environment.PATH = "/run/current-system/sw/bin";
    otherHome.services.caf-host.node.environment.HOME = "/root";
    noName.services.caf-host.node.environment."A B" = "x";
    twoLines.services.caf-host.node.environment.A = "x\nExecStartPre=/bin/false";
  };
  nodeText =
    sys: isDarwin:
    let
      cfg = sys.config.services.caf-host;
      fpkgs = nixpkgs.legacyPackages.${sys.config.nixpkgs.hostPlatform.system};
      files = import ./module/files.nix { inherit fpkgs lib cfg isDarwin; systemPrograms = { }; };
    in
    import ./module/node.nix { inherit fpkgs lib cfg; inherit (files) path utf8Locale; };
  nodeAccepted =
    system: lib.attrNames (lib.filterAttrs (_: change: !refused (nodeOf system) change) nodeChanges);
  hasClaude = lib.any (p: lib.getName p == "claude-code");

  nixosNode =
    let
      on = nodeOf samples.nixos { };
      node = nodeText on false;
      lines = lib.splitString "\n" node.unitText;
      links = sys: lib.filter (lib.hasInfix "caf-node.service") sys.config.systemd.tmpfiles.rules;
      pathOf = rule: lib.elemAt (lib.splitString " " rule) 1;
      missing = lib.filter (l: !(lib.elem l lines)) [
        "StartLimitIntervalSec=0"
        "Restart=always"
        "RestartSec=2"
        "RestartPreventExitStatus=3"
        "KillMode=mixed"
        "TimeoutStopSec=60"
        "Environment=\"PATH=/etc/profiles/per-user/caf/bin\""
        "Environment=\"APP_ROLE=node\""
        ''Environment="APP_NOTE=50%% of \"a\\b\""''
      ];
      accepted = nodeAccepted samples.nixos;
    in
    lib.filter (p: p != null) [
      (if lib.length (links on) == 2 && lib.all (lib.hasPrefix "L+ ") (links on) && lib.all (lib.hasSuffix node.unit) (links on)
       then null else "the unit is not linked with its option on")
      # The same two paths, or an old link would start the node at boot.
      (if lib.all (lib.hasPrefix "r ") (links nixosOn) && map pathOf (links nixosOn) == map pathOf (links on)
       then null else "the unit's links are not removed with its option off")
      (if missing == [ ] then null else "the unit lacks ${builtins.toJSON missing}")
      # Before `[Service]`, where systemd reads it.
      (if lib.hasInfix "StartLimitIntervalSec=0" (lib.head (lib.splitString "[Service]" node.unitText))
       then null else "the start limit is not off in [Unit]")
      (if lib.hasInfix "-caf-node-keeper ${nodeHome samples.nixos} bin/app start\n" node.unitText
       then null else "the keeper does not run the app's command")
      (if hasClaude on.config.users.users.caf.packages && !(hasClaude nixosOn.config.users.users.caf.packages)
       then null else "Claude Code is not in the profile exactly when the option is on")
      (if accepted == [ ] then null else "accepted ${builtins.toJSON accepted}")
      (if refused samples.workstation { services.caf-host.node = { enable = true; home = "/var/lib/caf/n"; command = "bin/app"; }; }
       then null else "the workstation role accepted a node")
    ];
  darwinNode =
    let
      on = nodeOf samples.darwin { };
      d = on.config.launchd.daemons.caf-node.serviceConfig;
      args = d.ProgramArguments;
      accepted = nodeAccepted samples.darwin;
    in
    lib.filter (p: p != null) [
      (if !(darwinOn.config.launchd.daemons ? caf-node) then null else "the daemon is there without its option")
      (if d.UserName == "caf" && d.KeepAlive == true && d.AbandonProcessGroup && d.ExitTimeOut == 60
       then null else "the daemon is not caf's, is given up on, or ends the agents with it")
      (if lib.head args == "/bin/sh" && lib.hasPrefix "/bin/wait4path /nix/store && " (lib.elemAt args 2)
          && lib.drop 3 args == (nodeText on true).command
       then null else "the keeper does not wait for the store's volume")
      (if d.EnvironmentVariables.APP_ROLE == "node" && d.EnvironmentVariables.PATH == "/etc/profiles/per-user/caf/bin"
       then null else "the daemon's environment")
      (if accepted == [ ] then null else "accepted ${builtins.toJSON accepted}")
    ];
in
{
  nixos-node = checkPg "nixos-node" nixosNode;
  darwin-node = checkPg "darwin-node" darwinNode;

  darwin-system-packages = holds "darwin-system-packages" (sameSystemPackages darwinOn darwinOff)
    "the module added to environment.systemPackages";
  darwin-gains-only-its-own =
    let r = gainsOnly darwinOn darwinOff darwinDiff; in holds "darwin-gains-only-its-own" r.ok r.message;
  darwin-revision = holds "darwin-revision" (darwinRevision == "${samples.revision}\n")
    "the revision file reads ${builtins.toJSON darwinRevision}";
  darwin-key-paths =
    let missed = notRefused samples.darwin; in
    holds "darwin-key-paths" (missed == [ ] && darwinKeyless) "accepted ${builtins.toJSON missed}, or the config holds a key";

  # A daemon whose program lies in the store starts through a program of the system that waits for
  # the store's volume, which may not be mounted yet at boot (F-961).
  darwin-store-wait =
    let
      daemons = (nodeOf samples.darwin { }).config.launchd.daemons;
      waits = name:
        let args = daemons.${name}.serviceConfig.ProgramArguments; in
        lib.take 3 args == [ "/bin/sh" "-c" ''/bin/wait4path /nix/store && exec "$0" "$@"'' ]
        && lib.length args > 3;
      missed = lib.filter (name: !(waits name)) [ "caf-node" "caf-postgres" "caf-wireguard" ];
    in
    holds "darwin-store-wait" (missed == [ ]) "started without the wait: ${toString missed}";

  darwin-postgres = checkPg "darwin-postgres" darwinPg;
  # A Linux machine cannot build darwin's programs file; that it evaluates to a derivation, and
  # the locale file's line, hold here.
  darwin-facts = holds "darwin-facts"
    (localeHolds darwinOn && lib.hasPrefix builtins.storeDir (builtins.unsafeDiscardStringContext
      "${darwinOn.config.environment.etc."caf-host/programs".source}"))
    "the locale file is not C.UTF-8, or the programs file does not evaluate";

  nixos-postgres = checkPg "nixos-postgres" nixosPg;
  nixos-system-packages = holds "nixos-system-packages" (sameSystemPackages nixosOn nixosOff)
    "the module added to environment.systemPackages";
  nixos-gains-only-its-own =
    let r = gainsOnly nixosOn nixosOff nixosDiff; in holds "nixos-gains-only-its-own" r.ok r.message;
  git-identity = holds "git-identity" (gitIdentity nixosOn false && gitIdentity darwinOn true)
    "caf's git config is not the fixed identity alone";
  nixos-key-paths =
    let missed = notRefused samples.nixos; in
    holds "nixos-key-paths" (missed == [ ] && nixosKeyless) "accepted ${builtins.toJSON missed}, or the config holds a key";

  workstation-gains-only-its-own =
    let r = gainsOnly wsOn wsOff wsDiff; in holds "workstation-gains-only-its-own" r.ok r.message;
  workstation-role = checkPg "workstation-role" wsProblems;
}
// (
  if linux then
    {
      nixos-sample = nixosOn.config.system.build.toplevel;
      workstation-sample = wsOn.config.system.build.toplevel;
      # The file the built system links into /etc, read back.
      nixos-revision = pkgs.runCommand "caf-host-nixos-revision" { } ''
        got=$(cat ${nixosOn.config.system.build.etc}/etc/caf-host/revision)
        [ "$got" = ${lib.escapeShellArg samples.revision} ] || { echo "revision file reads: $got" >&2; exit 1; }
        [ "$(wc -l < ${nixosOn.config.system.build.etc}/etc/caf-host/revision)" = 1 ]
        touch $out
      '';
      # F-375: the programs and locale files the built system links into /etc, read back. Every
      # program `Hosts.needs/1` lists and systemd-run is named by its path in the profile, and
      # the build of the file checked each is there.
      nixos-facts = pkgs.runCommand "caf-host-nixos-facts" { } ''
        etc=${nixosOn.config.system.build.etc}/etc/caf-host
        [ "$(cat $etc/locale)" = C.UTF-8 ] || { echo "locale file reads: $(cat $etc/locale)" >&2; exit 1; }
        grep -qx "$(printf 'os\tLinux')" $etc/programs || { echo "no os line" >&2; exit 1; }
        for n in sh mkdir rm flock rsync git dtach env ps kill sleep tail head wc nc locale mv df systemd-run; do
          grep -qx "$(printf '%s\t/etc/profiles/per-user/caf/bin/%s' $n $n)" $etc/programs \
            || { echo "programs file lacks $n" >&2; exit 1; }
        done
        touch $out
      '';
      # A Linux machine cannot build the darwin system; evaluating its derivation shows the
      # configuration is whole.
      darwin-sample-evaluates = holds "darwin-sample-evaluates"
        (lib.hasSuffix ".drv" (builtins.unsafeDiscardStringContext darwinOn.config.system.build.toplevel.drvPath))
        "the darwin system did not evaluate";
    }
  else
    {
      darwin-sample = darwinOn.config.system.build.toplevel;
    }
)
