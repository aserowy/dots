{
  config,
  lib,
  pkgs,
  ...
}:
with lib;

let
  cnfg = config.home.components.broot;
in
{
  options.home.components.broot.enable = mkEnableOption "broot";

  config = mkIf cnfg.enable {
    home = {
      packages = with pkgs; [
        bat
        broot
      ];

      file = {
        ".config/broot/conf.hjson".source = ./conf.hjson;
        ".config/broot/verbs.hjson".source = ./verbs.hjson;
        ".config/broot/skins/native-16.hjson".source = ./skins/native-16.hjson;
      };

      modules.nushell.appendedConfig = ''
        mkdir ($nu.data-dir | path join "vendor/autoload")
        broot --print-shell-function nushell | save -f ($nu.data-dir | path join "vendor/autoload/broot.nu")
      '';
    };
  };
}
