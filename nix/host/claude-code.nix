# The one pin of Claude Code: devenv.nix tests with it, and the host module gives it to a node's user.
#
# Claude Code ahead of nixpkgs: its package takes the release manifest, so naming the version
# and each host platform's checksum here takes a release the day it ships (F-748). A host on
# another platform needs its own entry, from the release's manifest.json.
{ claude-code }:

claude-code.override {
  manifest = {
    version = "2.1.354";
    platforms = {
      linux-x64 = {
        binary = "claude.zst";
        checksum = "0c55b4b22dc71e21a9083c3850a413c9659d820ef7fd56dd3faaacd463317b3b";
      };
      darwin-arm64 = {
        binary = "claude.zst";
        checksum = "a1b0784bb7e33f44664f9d5017838ccd266b2d63264b9087eb4b24e790a58ec0";
      };
    };
  };
}
