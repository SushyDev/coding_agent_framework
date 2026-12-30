# The one pin of Claude Code: devenv.nix tests with it, and the host module gives it to a node's user.
#
# Claude Code ahead of nixpkgs: its package takes the release manifest, so naming the version
# and each host platform's checksum here takes a release the day it ships (F-748). A host on
# another platform needs its own entry, from the release's manifest.json.
{ claude-code }:

claude-code.override {
  manifest = {
    version = "2.1.358";
    platforms = {
      linux-x64 = {
        binary = "claude.zst";
        checksum = "b6c7bb2d1f4e027908d26d995486368c4e28b394a9f2534d3dadfbc1660b3612";
      };
      darwin-arm64 = {
        binary = "claude.zst";
        checksum = "10d701d71c8f1905ae74e59ce61f726a2a2e728f4759c0d3d8e700e15ea6d817";
      };
    };
  };
}
