{
  config,
  lib,
  pkgs,
  ...
}:
with lib;

let
  cnfg = config.home.components.pi;

  # NOTE: pi writes to its own settings.json at runtime (e.g. `lastChangelogVersion` on
  # every first start after an update, `/settings` changes, `pi install` packages). A
  # read-only nix store symlink would break those writes, so the keys below are merged
  # into a mutable ~/.pi/agent/settings.json on activation instead. Keys set here always
  # win; everything pi adds on its own is kept.
  # Reference: https://pi.dev/docs (settings.md, configuration.md)
  settings = {
    # editor validation and completion when opening the generated file
    "$schema" = "https://pi.dev/schemas/settings.schema.json";

    # analytics are opt-in and default to false; pinned so that a click in the first-run
    # setup or `/settings` gets reverted on the next switch
    enableAnalytics = false;

    # project-local `.pi` dirs can ship extensions (arbitrary code) and a SYSTEM.md, so
    # always ask before trusting a cloned repo; only settable in the agent dir
    defaultProjectTrust = "ask";

    # derive colors from the terminal palette, like broot's native-16 skin, so pi follows
    # the terminal theme (bluloco) instead of shipping its own
    theme = "system";

    # keep version and key hints, drop the model scope line and the loaded-resource listing
    # printed on every start
    quietStartup = "header";

    # pi is bumped with every `nix flake update`; show a condensed changelog instead of
    # the full release notes each time
    collapseChangelog = true;
  };

  settingsFile = pkgs.writeText "pi-settings.json" (builtins.toJSON settings);

  mergeSettings = pkgs.writeShellScript "pi-merge-settings" ''
    set -eu
    dir="$HOME/.pi/agent"
    file="$dir/settings.json"

    mkdir -p "$dir"
    if [ -f "$file" ]; then
      # recursive merge, right side (nix managed) wins
      ${pkgs.jq}/bin/jq -s '.[0] * .[1]' "$file" ${settingsFile} > "$file.tmp"
    else
      ${pkgs.jq}/bin/jq '.' ${settingsFile} > "$file.tmp"
    fi
    mv "$file.tmp" "$file"
  '';
in
{
  options.home.components.pi.enable = mkEnableOption "pi coding agent";

  config = mkIf cnfg.enable {
    home = {
      packages = with pkgs; [
        pi-coding-agent
      ];

      sessionVariables = {
        # the version is pinned by flake.lock, so the pi.dev "new version" check on startup
        # only produces a nag that `pi update` cannot act on
        PI_SKIP_VERSION_CHECK = 1;
      };

      activation.piSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        run ${mergeSettings}
      '';
    };
  };
}
