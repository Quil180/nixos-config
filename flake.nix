{
  description = "Nixos config flake (Dendritic Pattern)";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    impermanence.url = "github:nix-community/impermanence";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixcord = {
      url = "github:kaylorben/nixcord";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    rose-pine-hyprcursor.url = "github:ndom91/rose-pine-hyprcursor";
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    hyprland.url = "github:hyprwm/Hyprland";
    stylix = {
      url = "github:nix-community/stylix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-flatpak.url = "github:gmodena/nix-flatpak/?ref=v0.6.0";
    flake-parts.url = "github:hercules-ci/flake-parts";
    import-tree.url = "github:vic/import-tree";
    quickshell = {
      url = "github:quickshell-mirror/quickshell";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    hermes-agent.url = "github:NousResearch/hermes-agent";
    oh-my-pi.url = "github:can1357/oh-my-pi";
    jovian.url = "github:Jovian-Experiments/Jovian-NixOS";
    creamlinux-installer = {
      type = "github";
      owner = "Novattz";
      repo = "creamlinux-installer";
      flake = false;
    };
    llama-cpp = {
      type = "github";
      owner = "ggml-org";
      repo = "llama.cpp";
      flake = false;
    };
    strata = {
      type = "github";
      owner = "simplexai-labs";
      repo = "PolyStrata";
      flake = false;
    };
    avalon = {
      type = "github";
      owner = "freriadoc";
      repo = "Avalon";
      flake = false;
    };
  };

  outputs =
    inputs@{ flake-parts, nixpkgs, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } (
      { config, lib, ... }:
      {
        imports = [
          (inputs.import-tree ./system)
          (inputs.import-tree ./users)
        ];

        options = {
          flake.homeModules = lib.mkOption {
            type = lib.types.lazyAttrsOf lib.types.unspecified;
            default = { };
          };
          configurations = {
            nixos = lib.mkOption {
              type = lib.types.lazyAttrsOf (
                lib.types.submodule {
                  options = {
                    module = lib.mkOption {
                      type = lib.types.deferredModule;
                    };
                    system = lib.mkOption {
                      type = lib.types.str;
                      default = "x86_64-linux";
                      description = "Platform this host builds for.";
                    };
                    tags = lib.mkOption {
                      type = lib.types.listOf lib.types.str;
                      default = [ ];
                      description = ''
                        Host traits, handed to every module of this host as the
                        `tags` specialArg (system side) and, via the matching
                        home target, to the home side as well. Shared modules
                        branch on them, e.g.
                        lib.mkIf (builtins.elem "laptop" tags) …
                        Suggested vocabulary: "laptop" "desktop" "asus" "rocm".
                      '';
                    };
                    integratedHome = lib.mkOption {
                      type = lib.types.bool;
                      default = false;
                      description = ''
                        Build quil's home profile into this host's NixOS
                        system (home-manager as a NixOS module), so
                        `nixos-rebuild switch` activates it. Such a host must
                        NOT also have a standalone "quil@<host>" home target;
                        the flake refuses to build one.
                      '';
                    };
                  };
                }
              );
            };
            home = lib.mkOption {
              type = lib.types.lazyAttrsOf (
                lib.types.submodule {
                  options.module = lib.mkOption {
                    type = lib.types.deferredModule;
                  };
                }
              );
            };
          };
        };

        config =
          let
            # Home modules and args every home build gets, whether
            # standalone (homeConfigurations) or integrated into a host.
            homeUpstreamModules = [
              inputs.stylix.homeModules.stylix
              inputs.nixcord.homeModules.nixcord
              inputs.nix-flatpak.homeManagerModules.nix-flatpak
              inputs.agenix.homeManagerModules.default
              # The home `persist.*` option, so any home module can declare its state.
              config.flake.homeModules.persistOptions
            ];
            homeArgs =
              {
                username,
                hostname,
                system,
                tags,
              }:
              {
                inherit
                  inputs
                  username
                  hostname
                  system
                  tags
                  ;
                dotfilesDir = "/home/${username}/.dotfiles";
              };

            # home-manager as a NixOS module, for hosts with integratedHome.
            # Same profile, upstream modules and args as the standalone target.
            integratedHomeModule =
              name: host:
              { options, ... }:
              {
                imports = [ inputs.home-manager.nixosModules.home-manager ];

                config = {
                  home-manager = {
                    # Own pkgs, like standalone: the profile and stylix's home
                    # module both set nixpkgs.* options, which useGlobalPkgs forbids.
                    useGlobalPkgs = false;
                    useUserPackages = true;
                    backupFileExtension = "backup";
                    extraSpecialArgs = homeArgs {
                      username = "quil";
                      hostname = name;
                      inherit (host) system tags;
                    };
                    sharedModules = homeUpstreamModules ++ [
                      {
                        # stylix auto-enables Qt theming (qtct + kvantum) only
                        # under NixOS; keep the home identical to standalone.
                        # Flip this to true to try it.
                        stylix.targets.qt.enable = lib.mkDefault false;
                      }
                    ];
                    users.quil = config.flake.homeModules.quil;
                  };
                }
                # stylix's NixOS module would otherwise inject its home module
                # a second time and mirror the (unset) system theme into it;
                # the home profile themes itself exactly as it does standalone.
                // lib.optionalAttrs (options ? stylix) {
                  stylix.homeManagerIntegration.autoImport = false;
                };
              };

            nixosConfigurations = lib.mapAttrs (
              name: host:
              nixpkgs.lib.nixosSystem {
                inherit (host) system;
                specialArgs = {
                  inherit inputs;
                  username = "quil";
                  hostname = name;
                  inherit (host) system;
                  inherit (host) tags;
                };
                modules = [
                  host.module
                  # Only what every host (desktop, VM, LXC) uses. Feature-specific
                  # upstream modules are imported by the module that needs them:
                  # stylix by `workstation`, jovian by `games`, impermanence by
                  # `persist`.
                  inputs.agenix.nixosModules.default
                  inputs.disko.nixosModules.disko
                  # The `persist.*` option, so any module can declare its state.
                  config.flake.nixosModules.persistOptions
                ]
                ++ lib.optional host.integratedHome (integratedHomeModule name host);
              }
            ) config.configurations.nixos;

            homeConfigurations = lib.mapAttrs (

              name: user:
              let
                # Home targets are named "<user>@<host>". home-manager's own
                # flake resolution probes $USER@$(hostname -f|-s) before falling
                # back to a bare "$USER", so `home-manager switch --flake <dir>`
                # with no attribute (the `updh` alias) picks the right target per
                # machine. A bare "<user>" target still works and gets no tags.
                parts = lib.splitString "@" name;
                username = builtins.head parts;
                hostname = if builtins.length parts > 1 then builtins.elemAt parts 1 else null;
                host = if hostname == null then null else config.configurations.nixos.${hostname} or null;
                # Platform and traits are declared once, on the host entry.
                system = if host == null then "x86_64-linux" else host.system;
              in
              # Two home-manager generations fighting over the same ~ is the
              # failure this guards against.
              if host != null && host.integratedHome then
                throw ''
                  home target "${name}": host "${hostname}" has integratedHome = true,
                  so its home is built by `nixos-rebuild switch`. Remove this
                  standalone target (users/${username}/targets.nix).
                ''
              else
                inputs.home-manager.lib.homeManagerConfiguration {
                  pkgs = nixpkgs.legacyPackages.${system};
                  extraSpecialArgs = homeArgs {
                    inherit username hostname system;
                    tags = if host == null then [ ] else host.tags;
                  };
                  modules = [ user.module ] ++ homeUpstreamModules;
                }
            ) config.configurations.home;

            # Device-overridable disko configs for the installer: disko's
            # --argstr device threads into this function (cli.nix builds it
            # with --argstr), so `nixos-install-drive --device /dev/sda` can
            # retarget a host whose module hardcodes /dev/nvme0n1. The disko
            # CLI prefers diskoConfigurations over the nixosConfigurations
            # path when both exist.
            diskoConfigurations = lib.mapAttrs (
              name: _host:
              {
                device ? null,
                lib,
                ...
              }:
              let
                sys = builtins.getAttr name nixosConfigurations;
                defs = sys.options.disko.devices.definitions;
                diskNames = builtins.attrNames (sys.config.disko.devices.disk or { });
                override = lib.optionalAttrs (device != null && builtins.length diskNames == 1) {
                  # Priority 10 overrides both plain definitions (100) and lib.mkForce (50).
                  disk.${builtins.head diskNames}.device = lib.mkOverride 10 device;
                };
              in
              {
                disko.devices = lib.mkMerge (defs ++ [ override ]);
              }
            ) config.configurations.nixos;

            # The offline installer ISO: the same installer module, but with
            # the personal machines' closures, their disko scripts and the
            # home-manager activation packages preloaded so an install can
            # run with no network at all. Built HERE (the outputs layer)
            # because the preloaded store contents are computed from the
            # nixosConfigurations/homeConfigurations attrsets above — doing
            # that inside a configurations.nixos module would evaluate the
            # flake outputs while config.flake.nixosConfigurations is still
            # being enumerated (eval-order cycle).
            offlineHosts = [
              "snowflake"
              "moraine"
            ];
            storePath = drv: builtins.unsafeDiscardStringContext (builtins.toString drv);
            # Integrated hosts carry their home inside the toplevel; only
            # standalone ones need a separate activation package.
            standaloneHome = name: !config.configurations.nixos.${name}.integratedHome;
            toplevelOf = name: storePath nixosConfigurations.${name}.config.system.build.toplevel;
            diskoScriptOf = name: storePath nixosConfigurations.${name}.config.system.build.destroyFormatMount;
            activationOf = name: storePath homeConfigurations."quil@${name}".activationPackage;
            deviceOf = name: nixosConfigurations.${name}.config.disko.devices.disk.sdb.device;
            # The root of quil's enabled home persistence (e.g. /persist), or
            # null; the installer puts the key and dotfiles under it.
            persistRootOf =
              name:
              let
                ps =
                  ((nixosConfigurations.${name}.config.home-manager.users or { }).quil or { }).home.persistence
                    or { };
                roots = builtins.filter (r: ps.${r}.enable) (builtins.attrNames ps);
              in
              if roots == [ ] then null else builtins.head roots;

            # Lines the installer's `offline_path` parser understands:
            #   <type> <key> <store-path-or-device>
            offlineTargetsText =
              builtins.concatStringsSep "\n" (
                builtins.concatLists (
                  map (
                    name:
                    [
                      "toplevel ${name} ${toplevelOf name}"
                      "disko ${name} ${diskoScriptOf name}"
                      "device ${name} ${deviceOf name}"
                    ]
                    ++ lib.optional (standaloneHome name) "home quil@${name} ${activationOf name}"
                    ++ lib.optional (persistRootOf name != null) "persisthome ${name} ${persistRootOf name}"
                  ) offlineHosts
                )
              )
              + "\n";

            offlineStoreContents = builtins.concatLists (
              map (
                name:
                [
                  nixosConfigurations.${name}.config.system.build.toplevel
                  nixosConfigurations.${name}.config.system.build.destroyFormatMount
                ]
                ++ lib.optional (standaloneHome name) homeConfigurations."quil@${name}".activationPackage
              ) offlineHosts
            );

            # Same wiring as the per-host mapAttrs above, so the offline
            # target also gets agenix + disko modules.
            installerOfflineSystem = nixpkgs.lib.nixosSystem {
              system = "x86_64-linux";
              specialArgs = {
                inherit inputs;
                username = "quil";
                hostname = "installer-offline";
                system = "x86_64-linux";
                tags = [ ];
              };
              modules = [
                ((import ./lib/installer-module.nix) {
                  storeContents = offlineStoreContents;
                  targetsText = offlineTargetsText;
                })
                inputs.agenix.nixosModules.default
                inputs.disko.nixosModules.disko
              ];
            };
          in
          {
            _module.args = {
              topConfig = config;
            };

            systems = [
              "x86_64-linux"
            ];

            flake = {
              inherit
                homeConfigurations
                diskoConfigurations
                ;

              # Map-attrs hosts plus the offline installer (which can't live
              # in configurations.nixos for the eval-order reason above). CI
              # reads this attrNames list, so the installer lands on the
              # matrix automatically.
              nixosConfigurations = nixosConfigurations // {
                installer-offline = installerOfflineSystem;
              };
            };

            perSystem =
              { pkgs, system, ... }:
              let
                # The one-command installer (system/installer/nixos-install-drive.sh).
                installPkg = (import ./lib/install-script.nix) {
                  inherit pkgs lib;
                  diskoPkg = inputs.disko.packages.${system}.disko;
                };
                persistMigratePkg = (import ./lib/persist-migrate.nix) { inherit pkgs; };
              in
              {
                formatter = pkgs.nixfmt;

                # disko as a runnable CLI (`nix run .#disko`), for stock-ISO installs.
                packages.disko = inputs.disko.packages.${system}.disko;

                # The one-command installer for fresh machines, e.g. from a stock
                # NixOS live ISO:
                #   nix run github:Quil180/nixos-config#install -- --host moraine
                packages.install = installPkg;

                # Installer ISOs (`nix build .#iso` / `nix build .#iso-offline`).
                packages.iso = nixosConfigurations.installer.config.system.build.isoImage;
                packages.iso-offline = installerOfflineSystem.config.system.build.isoImage;

                apps.install = {
                  type = "app";
                  program = "${installPkg}/bin/nixos-install-drive";
                  meta.description = "Installer for fresh machines to install NixOS";
                };

                # One-time copy of a running machine's state into /persist,
                # before its first boot with impermanence (`nix run .#persist-migrate`).
                packages.persist-migrate = persistMigratePkg;
                apps.persist-migrate = {
                  type = "app";
                  program = "${persistMigratePkg}/bin/persist-migrate";
                  meta.description = "Copy live state into /persist before enabling impermanence";
                };

                devShells.default = pkgs.mkShell {
                  packages = [
                    pkgs.nixos-rebuild
                    pkgs.home-manager
                    pkgs.statix
                    pkgs.deadnix
                  ];
                };

                # Ad-hoc ROCm/HIP environment for building and benchmarking PolyStrata
                # against the locally cached Qwen4-35B-A3B GGUF.
                devShells.strata-hip =
                  let
                    strataPython = pkgs.python3.withPackages (
                      ps: with ps; [
                        jinja2
                        numpy
                        pillow
                        psutil
                        pyyaml
                        regex
                        requests
                        tqdm
                        zstandard
                      ]
                    );
                  in
                  pkgs.mkShell {
                    packages = [
                      pkgs.cmake
                      pkgs.git
                      pkgs.ninja
                      pkgs.pkg-config
                      pkgs.rocmPackages.clr
                      pkgs.rocmPackages.hipblas
                      pkgs.rocmPackages.hipblaslt
                      pkgs.rocmPackages.rocblas
                      pkgs.rocmPackages.rocm-smi
                      strataPython
                    ];

                    env = {
                      HSA_OVERRIDE_GFX_VERSION = "10.3.0";
                      HIP_VISIBLE_DEVICES = "0";
                      CMAKE_HIP_COMPILER = "${pkgs.rocmPackages.clr.hipClangPath}/clang++";
                      ROCM_PATH = "${pkgs.rocmPackages.clr}";
                    };

                    shellHook = ''
                      qwen4_dir=(/var/cache/llama-cpp/models--unsloth--Qwen4-35B-A3B-GGUF/snapshots/*/UD-Q4_K_M)
                      if [ -d "''${qwen4_dir[0]}" ]; then
                        export QWEN4_GGUF_SHARD1="''${qwen4_dir[0]}/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf"
                        export QWEN4_GGUF_SHARD2="''${qwen4_dir[0]}/Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf"
                      fi
                      echo "Strata HIP shell ready (gfx1030 via HSA_OVERRIDE_GFX_VERSION=$HSA_OVERRIDE_GFX_VERSION)."
                      echo "  QWEN4_GGUF_SHARD1=''${QWEN4_GGUF_SHARD1:-not found}"
                      echo "  QWEN4_GGUF_SHARD2=''${QWEN4_GGUF_SHARD2:-not found}"
                    '';
                  };

                # Lint checks, enforced: `nix flake check` (and CI) fail on any
                # unformatted file, statix warning or unused binding. Fix with
                # `nix fmt`, `statix fix` and `deadnix -e`.
                checks.nixfmt = pkgs.runCommandLocal "nixfmt-check" { } ''
                  find ${./.} -name '*.nix' -exec ${pkgs.nixfmt}/bin/nixfmt --check {} +
                  touch $out
                '';

                checks.statix = pkgs.runCommandLocal "statix-check" { } ''
                  ${pkgs.statix}/bin/statix check --config ${./statix.toml} ${./.}
                  touch $out
                '';

                checks.deadnix = pkgs.runCommandLocal "deadnix-check" { } ''
                  ${pkgs.deadnix}/bin/deadnix --fail ${./.}
                  touch $out
                '';
              };
          };
      }
    );
}
