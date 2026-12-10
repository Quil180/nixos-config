{
  topConfig,
  lib,
  ...
}:
{
  flake.homeModules.hyprland =
    {
      pkgs,
      inputs,
      tags,
      ...
    }:
    {
      # importing configs for quickshell, foot, and wlogout, and rofi
      imports = [
        topConfig.flake.homeModules.quickshell
        topConfig.flake.homeModules.dunst
        topConfig.flake.homeModules.rofi
        topConfig.flake.homeModules.binds
        topConfig.flake.homeModules.misc
        topConfig.flake.homeModules.monitors
        topConfig.flake.homeModules.startup
        topConfig.flake.homeModules.power-management
      ];

      # cliphist's clipboard history (Super+V), kept across reboots.
      persist.directories = [ ".cache/cliphist" ];

      home.packages = with pkgs; [
        # bare essentials
        adwaita-icon-theme
        inputs.rose-pine-hyprcursor.packages.${pkgs.stdenv.hostPlatform.system}.default # hyprcursor
        rose-pine-cursor
        grimblast # for screenshotting
        nwg-look # gtk settings editor
        qt5.qtwayland # graphics backend
        qt6.qtwayland # graphics backend
        wayland-logout # for easy logout
        wlogout # to easily logout
        wlr-randr # to change display primacy
        xdg-utils # xwayland support
        hyprpolkitagent # polkit
        cliphist # clipboard history
        wl-clipboard # clipboard utilities (wl-copy, wl-paste)
        wtype # virtual keypress simulation for Wayland
        hyprlock # screen locker
      ];

      programs.hyprlock = {
        enable = true;
      };

      # enabling hyprland and xwayland
      wayland.windowManager.hyprland = {
        enable = true;
        configType = "lua";
        package = inputs.hyprland.packages.${pkgs.stdenv.hostPlatform.system}.hyprland;
        portalPackage =
          inputs.hyprland.packages.${pkgs.stdenv.hostPlatform.system}.xdg-desktop-portal-hyprland;
        xwayland.enable = true;
        systemd = {
          enable = true;
          variables = [ "--all" ];
        };
        settings = {
          # Remove gaps when there's only one tiled window on a workspace
          workspace_rule = [
            {
              workspace = "w[t1]";
              gaps_in = 0;
              gaps_out = 0;
              no_border = true;
            }
          ];
          config = {
            # Gap settings
            general = {
              gaps_in = 5; # gaps between windows
              gaps_out = 5; # gaps from windows to screen edge
            };
            cursor = {
              no_hardware_cursors = true;
            };
            xwayland = {
              force_zero_scaling = true;
            };
            render = {
              direct_scanout = 2;
            };
          };
          env = [
            {
              _args = [
                "HYPRCURSOR_THEME"
                "rose-pine-hyprcursor"
              ];
            }
            {
              _args = [
                "HYPRCURSOR_SIZE"
                "24"
              ];
            }
            {
              _args = [
                "XCURSOR_THEME"
                "rose-pine-hyprcursor"
              ];
            }
            {
              _args = [
                "XCURSOR_SIZE"
                "24"
              ];
            }

            {
              _args = [
                "WLR_NO_HARDWARE_CURSORS"
                "1"
              ];
            }
            {
              _args = [
                "AQ_NO_HARDWARE_CURSORS"
                "1"
              ];
            }
          ]
          # Hybrid-AMD laptops only: pin the render node pair. On a desktop a
          # hardcoded card1/card2 can select the wrong GPU, so let Hyprland pick.
          ++ lib.optional (builtins.elem "laptop" tags) {
            _args = [
              "AQ_DRM_DEVICES"
              "/dev/dri/card2:/dev/dri/card1"
            ];
          }
          ++ [
            {
              _args = [
                "ELECTRON_OZONE_PLATFORM_HINT"
                "wayland"
              ];
            }
            {
              _args = [
                "MOZ_ENABLE_WAYLAND"
                "1"
              ];
            }
          ];
          window_rule = [
            # XWayland Video Bridge
            {
              match = {
                class = "xwaylandvideobridge";
              };
              opacity = "0.0 override";
              no_anim = true;
              no_initial_focus = true;
              max_size = [
                1
                1
              ];
              no_blur = true;
              no_focus = true;
            }

            # Terminal & Browser Opacity
            {
              match = {
                class = "foot";
              };
              opacity = "0.9 override 0.85 override";
            }
            {
              match = {
                class = "firefox";
              };
              opacity = "1.0 override 0.95 override";
            }
          ];
          layer_rule = [
            {
              match = {
                namespace = "quickshell-bar";
              };
              blur = true;
              xray = 1;
              ignore_alpha = 0.2;
            }
            {
              match = {
                namespace = "rofi";
              };
              blur = true;
              ignore_alpha = 0.2;
            }
          ];
        };
        plugins = [
          # to add more plugins just use the following
          # inputs.hyprland-plugins.packages.${pkgs.stdenv.hostPlatform.system}.blahblah
        ];
      };

      xdg.portal = {
        enable = true;
        extraPortals = [
          pkgs.xdg-desktop-portal-gtk
        ];
        config = {
          common = {
            default = [ "gtk" ];
            "org.freedesktop.impl.portal.FileChooser" = [ "gtk" ];
            "org.freedesktop.impl.portal.OpenURI" = [ "gtk" ];
          };
          hyprland = {
            default = [
              "hyprland"
              "gtk"
            ];
            "org.freedesktop.impl.portal.FileChooser" = [ "gtk" ];
            "org.freedesktop.impl.portal.OpenURI" = [ "gtk" ];
          };
        };
      };
    };
}
