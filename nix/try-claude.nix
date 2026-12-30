# Claude Code `version` for a trial (bin/try-claude), built as nix/host/claude-code.nix builds the
# pinned one: the same nixpkgs, from devenv.lock, and the same package. The manifest is the
# vendor's own for that release, and Nix refuses a program whose checksum is not the manifest's.
{ version }:

let
  lock = (builtins.fromJSON (builtins.readFile ../devenv.lock)).nodes.nixpkgs.locked;
  pkgs = import (builtins.fetchTree { inherit (lock) type owner repo rev narHash; }) {
    config.allowUnfreePredicate = p: (p.pname or "") == "claude-code";
  };
  # The manifest of the compressed programs, the one nixpkgs' package reads.
  manifest = builtins.fetchurl
    "https://downloads.claude.ai/claude-code-releases/${version}/manifest.zst.json";
in
pkgs.claude-code.override { manifest = builtins.fromJSON (builtins.readFile manifest); }
