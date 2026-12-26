# The node's service (F-891, unit 6a): the keeper's script (`../node/caf-node-keeper.sh`), its
# environment and what may not be set, and the unit of the user's own systemd. Pure, as files.nix is.
# nixos.nix links the unit, and darwin.nix gives the same command to launchd.
#
# A unit of the user and not of the system: a switch starts the node again as `caf`, with no root.
{ fpkgs, lib, cfg, path, utf8Locale }:

let
  inherit (cfg) node;

  keeper = fpkgs.writeScript "caf-node-keeper" (
    "#!${fpkgs.bash}/bin/bash\n" + builtins.readFile ../node/caf-node-keeper.sh
  );

  command = [ "${keeper}" node.home node.command ] ++ node.arguments;

  # The keeper takes coreutils and flock from the user's profile, and the node its programs.
  own = {
    PATH = path;
    LC_ALL = utf8Locale;
    LANG = utf8Locale;
  };
  environment = node.environment // own;

  # systemd reads `%` as the start of a specifier, and `\` and `"` within quotes.
  quoted = text: ''"${lib.replaceStrings [ "\\" "\"" "%" ] [ "\\\\" "\\\"" "%%" ] text}"'';

  # Every word of `ExecStart` is of characters that systemd takes as they are (the options' types).
  unitText = ''
    [Unit]
    Description=The coding agent framework's node
    # The keeper goes on trying, with a wait of its own. Systemd's limit would end that for good.
    StartLimitIntervalSec=0

    [Service]
    Type=exec
    ExecStart=${lib.concatStringsSep " " command}
    WorkingDirectory=${cfg.home}
    UMask=0077
    Restart=always
    # A good release has no count, so nothing in the keeper slows its restarts.
    RestartSec=2
    # No release is named yet. The first switch starts the unit.
    RestartPreventExitStatus=3
    # A stop goes to the keeper alone, which marks it and passes it on. An agent is in a scope of its
    # own (`scope: :systemd_user` in the node's config), so what is killed at the end is the node's:
    # also a node whose keeper was killed alone.
    KillMode=mixed
    # Longer than the 30 s the keeper gives the node.
    TimeoutStopSec=60
  ''
  + lib.concatStrings (lib.mapAttrsToList (n: v: "Environment=${quoted "${n}=${v}"}\n") environment);

  badNames = lib.filter (n: builtins.match "[A-Za-z_][A-Za-z0-9_]*" n == null) (lib.attrNames node.environment);
  taken = lib.attrNames (lib.intersectAttrs (own // { HOME = ""; USER = ""; LOGNAME = ""; }) node.environment);
  steps = lib.drop 1 (lib.splitString "/" node.home);
in
{
  inherit command environment unitText;

  # The file has the unit's own name, since systemd reads a link to another name as an alias.
  unit = "${fpkgs.writeTextDir "caf-node.service" unitText}/caf-node.service";

  assertions = lib.optionals node.enable [
    {
      assertion = cfg.role == "pool";
      message = "services.caf-host.node is for a pool host: on the workstation the app itself runs.";
    }
    {
      assertion =
        lib.hasPrefix "${cfg.home}/" node.home && !(lib.any (s: s == "" || s == "." || s == "..") steps);
      message = "services.caf-host.node.home must be under ${cfg.home}.";
    }
    {
      assertion = badNames == [ ] && taken == [ ];
      message = "services.caf-host.node.environment may not set ${lib.concatStringsSep ", " (badNames ++ taken)}: the module or the system sets it, or it is no variable's name.";
    }
  ];
}
