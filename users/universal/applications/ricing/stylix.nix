_: {
  flake.homeModules.stylix =
    { pkgs, ... }:
    let
      wallpaper = ../../../../wallpaper.png;
    in
    {
      stylix = {
        enable = true;
        # Track nixos-unstable + home-manager master without warning when Stylix's
        # release string hasn't bumped yet after a NixOS branch-off.
        enableReleaseChecks = false;
        polarity = "dark";

        image = wallpaper;

        cursor = {
          package = pkgs.rose-pine-cursor;
          name = "BreezeX-RosePine-Linux";
          size = 24;
        };
        fonts = {
          monospace = {
            package = pkgs.iosevka;
            name = "iosevka";
          };
          sansSerif = {
            package = pkgs.iosevka;
            name = "iosevka";
          };
          serif = {
            package = pkgs.iosevka;
            name = "iosevka";
          };
        };

        opacity = {
          desktop = 0.0;
          terminal = 1.0;
        };

        targets = {
          nixcord.enable = false;
          firefox = {
            colorTheme.enable = true;
            enable = true;
          };
        };
      };
    };
}
