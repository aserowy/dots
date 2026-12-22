{ noctalia, pkgs, ... }:
let
  # NOTE: services.pipewire.jack.enable is deprecated (global LD_LIBRARY_PATH), so only reaper
  # gets pipewire's libjack, like `pw-jack reaper` would, to keep its JACK backend working
  reaper = pkgs.symlinkJoin {
    name = "reaper";
    paths = [ pkgs.reaper ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/reaper \
        --prefix LD_LIBRARY_PATH : ${pkgs.pipewire.jack}/lib
    '';
  };
in
{
  imports = [
    noctalia.homeModules.default

    ./base.nix
    ./modules/noctalia
  ];

  home = {
    components = {
      bitwarden.enable = true;
      ghostty.enable = true;

      # NOTE: fallback terminal
      kitty.enable = true;
    };

    modules = {
      console.enable = true;
      gaming.enable = true;
      noctalia.enable = true;
    };

    packages = with pkgs; [
      discord
      euro-office-desktopeditors
      firefox
      nautilus
      nextcloud-client
      pyfa
      reaper
      rustdesk-flutter
      signal-desktop
      spotify
    ];
  };
}
