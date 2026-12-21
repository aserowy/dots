{ noctalia, pkgs, ... }:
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
