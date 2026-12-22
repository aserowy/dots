{
  config,
  lib,
  pkgs,
  ...
}:
with lib;

let
  cnfg = config.home.modules.console;
in
{
  options.home.modules.console.enable = mkEnableOption "console";

  config = mkIf cnfg.enable {
    home = {
      components = {
        broot.enable = true;
        git.enable = true;
        pi.enable = true;
        television.enable = true;
        zellij.enable = true;
      };

      modules = {
        aiagents.enable = true;
        neocode.enable = true;
        nushell.enable = true;
      };

      packages = with pkgs; [
        bat
        bottom
        curl
        fd
        lazygit

        unixtools.watch
      ];
    };
  };
}
