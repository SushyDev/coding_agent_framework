# The leak check as a package: caf-leak-check.sh under dash, with the tools it runs itself
# (coreutils, find, grep, sed, awk, git, and on Linux ss, ps and getent) first on its PATH, so
# two hosts snapshot alike. The user's own PATH is read from a fresh login, never from this one,
# and the system's own systemctl, crontab and launchctl come after the tools.
{ pkgs, lib }:

let
  tools =
    [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.gawk
      pkgs.git
    ]
    ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [
      pkgs.iproute2
      pkgs.procps
      pkgs.getent
    ];
in
pkgs.runCommand "caf-leak-check"
  {
    meta = {
      description = "Shows a pool host's own user unchanged by joining the pool and by a run";
      mainProgram = "caf-leak-check";
    };
  }
  ''
    mkdir -p $out/bin
    {
      echo '#!${pkgs.dash}/bin/dash'
      echo 'PATH=${lib.makeBinPath tools}:/run/wrappers/bin:''${PATH:-}:/run/current-system/sw/bin:/usr/bin:/bin:/usr/sbin:/sbin'
      echo 'export PATH'
      tail -n +2 ${./caf-leak-check.sh}
    } > $out/bin/caf-leak-check
    chmod +x $out/bin/caf-leak-check
  ''
