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
      added = [ "caf-host/revision" "profiles/per-user/caf" "ssh/authorized_keys.d/caf" ];
      # The directory of every unit (each is compared under `units`) and the directory of every
      # module's tmpfiles rules, which the caf user's lines join.
      changed = [ "systemd/system" "tmpfiles.d" ];
    };
    units = {
      added = [ "caf-wireguard.service" "user-450.slice" ];
      # The unit that sets linger lists every user with linger on; the one that applies tmpfiles
      # rules at activation names their directory.
      changed = [ "linger-users.service" "systemd-tmpfiles-resetup.service" ];
    };
  };
  darwinDiff = {
    users = { added = [ "caf" ]; changed = [ ]; };
    groups = { added = [ "caf" ]; changed = [ ]; };
    etc = { added = [ "caf-host/revision" "profiles/per-user/caf" "ssh/nix_authorized_keys.d/caf" ]; changed = [ ]; };
    daemons = {
      added = [ "caf-wireguard" ];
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
in
{
  darwin-system-packages = holds "darwin-system-packages" (sameSystemPackages darwinOn darwinOff)
    "the module added to environment.systemPackages";
  darwin-gains-only-its-own =
    let r = gainsOnly darwinOn darwinOff darwinDiff; in holds "darwin-gains-only-its-own" r.ok r.message;
  darwin-revision = holds "darwin-revision" (darwinRevision == "${samples.revision}\n")
    "the revision file reads ${builtins.toJSON darwinRevision}";
  darwin-key-paths =
    let missed = notRefused samples.darwin; in
    holds "darwin-key-paths" (missed == [ ] && darwinKeyless) "accepted ${builtins.toJSON missed}, or the config holds a key";

  nixos-system-packages = holds "nixos-system-packages" (sameSystemPackages nixosOn nixosOff)
    "the module added to environment.systemPackages";
  nixos-gains-only-its-own =
    let r = gainsOnly nixosOn nixosOff nixosDiff; in holds "nixos-gains-only-its-own" r.ok r.message;
  nixos-key-paths =
    let missed = notRefused samples.nixos; in
    holds "nixos-key-paths" (missed == [ ] && nixosKeyless) "accepted ${builtins.toJSON missed}, or the config holds a key";
}
// (
  if linux then
    {
      nixos-sample = nixosOn.config.system.build.toplevel;
      # The file the built system links into /etc, read back.
      nixos-revision = pkgs.runCommand "caf-host-nixos-revision" { } ''
        got=$(cat ${nixosOn.config.system.build.etc}/etc/caf-host/revision)
        [ "$got" = ${lib.escapeShellArg samples.revision} ] || { echo "revision file reads: $got" >&2; exit 1; }
        [ "$(wc -l < ${nixosOn.config.system.build.etc}/etc/caf-host/revision)" = 1 ]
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
