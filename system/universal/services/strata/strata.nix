_: {
  flake.nixosModules.strata =
    {
      config,
      hostname,
      inputs,
      lib,
      pkgs,
      username,
      ...
    }:
    let
      cfg = config.services.strata;

      rocmProfiles = {
        snowflake = {
          targets = "gfx1030";
          hsaOverrideGfxVersion = "10.3.0";
          hipVisibleDevices = "0";
          vramReserveMib = 448;
          env = {
            # On 38 GiB RAM, leave pinned-memory headroom for verify staging (--prefill 4096 / --spec 4)
            STRATA_ARENA_PIN_GIB = "16";
          };
        };
        moraine = {
          targets = "gfx1201";
          hsaOverrideGfxVersion = null;
          hipVisibleDevices = null;
          vramReserveMib = 1024;
          env = { };
        };
      };
      hostProfile = rocmProfiles.${hostname} or rocmProfiles.snowflake;

      strataPython = pkgs.python3.withPackages (
        ps: with ps; [
          huggingface-hub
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

      strataPkg = pkgs.stdenv.mkDerivation {
        pname = "strata-hip";
        version = "0.1.74.2";
        src = inputs.strata;

        nativeBuildInputs = [
          pkgs.cmake
          pkgs.makeWrapper
          pkgs.ninja
          pkgs.pkg-config
        ];

        buildInputs = [
          pkgs.rocmPackages.clr
          pkgs.rocmPackages.hipblas
          pkgs.rocmPackages.hipblaslt
          pkgs.rocmPackages.rocblas
        ];

        cmakeDir = "../engine";

        cmakeFlags = [
          (lib.cmakeFeature "CMAKE_BUILD_TYPE" "Release")
          (lib.cmakeBool "STRATA_ENABLE_HIP" true)
          (lib.cmakeBool "STRATA_ENABLE_CUDA" false)
          (lib.cmakeBool "STRATA_BUILD_TESTS" false)
          (lib.cmakeFeature "STRATA_GEOMETRY" cfg.geometry)
          (lib.cmakeFeature "CMAKE_HIP_ARCHITECTURES" cfg.rocmGpuTargets)
          (lib.cmakeFeature "CMAKE_HIP_COMPILER" "${pkgs.rocmPackages.clr.hipClangPath}/clang++")
        ];

        ninjaFlags = [
          "strata"
          "strata-device"
        ];

        postBuild = ''
          cmake -G Ninja -S ../engine/src/q4lite -B ../build-q4lite \
            -DCMAKE_BUILD_TYPE=Release \
            -DQ4LITE_HIP=ON \
            -DQ4LITE_HIP_ARCH=${lib.escapeShellArg cfg.rocmGpuTargets} \
            -DQ4LITE_VENDORED_ZSTD=ON \
            -DCMAKE_CXX_FLAGS=-DSTRATA_GGUF_MAIN_DISABLED=1 \
            -DCMAKE_HIP_COMPILER=${pkgs.rocmPackages.clr.hipClangPath}/clang++
          cmake --build ../build-q4lite --target strata-q4-lite -j "$NIX_BUILD_CORES"
        '';

        installPhase = ''
          runHook preInstall

          mkdir -p $out/bin $out/share/strata
          install -m 755 strata strata-device ../build-q4lite/strata-q4-lite $out/bin/
          cp -r ${inputs.strata}/terminal $out/share/strata/terminal
          chmod -R u+w $out/share/strata/terminal

          makeWrapper ${strataPython}/bin/python3 $out/bin/strata-server \
            --add-flags "$out/share/strata/terminal/serve/server.py"

          runHook postInstall
        '';
      };

      strataPreparePkg =
        pkgs.runCommand "strata-prepare"
          {
            nativeBuildInputs = [ pkgs.makeWrapper ];
          }
          ''
            mkdir -p $out/bin $out/share/strata
            cp ${./_prepare.py} $out/share/strata/prepare.py
            makeWrapper ${strataPython}/bin/python3 $out/bin/strata-prepare \
              --add-flags "$out/share/strata/prepare.py"
          '';

      prepareArgs = [
        "--hf-repo"
        cfg.hfRepo
        "--cache-dir"
        "/var/cache/strata"
        "--state-dir"
        "/var/lib/strata"
        "--strata-bin"
        "${strataPkg}/bin/strata"
        "--strata-q4-lite-bin"
        "${strataPkg}/bin/strata-q4-lite"
        "--tools-dir"
        "${strataPkg}/share/strata/terminal/tools"
        "--prefill"
        (toString cfg.prefill)
        "--max-context"
        (toString cfg.maxContext)
        "--kv"
        cfg.kv
        "--spec"
        (toString cfg.spec)
        "--vram-reserve-mib"
        (toString cfg.vramReserveMib)
      ]
      ++ lib.optional cfg.mmapExperts "--mmap-experts"
      ++ lib.optional (!cfg.mtp) "--no-mtp"
      ++ map (a: "--extra-arg=${a}") cfg.extraArgs;
    in
    {
      # Stops strata while cardwire has the dGPU blocked (laptops only).
      imports = [ ./_gpu-coupling.nix ];

      options.services.strata = {
        enable = lib.mkEnableOption "Strata HIP LLM inference server";

        hfRepo = lib.mkOption {
          type = lib.types.str;
          # default = "unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M";
          default = "AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF:Q4_K_M";
          description = "Hugging Face repo and optional :quant/tier selector (e.g. unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M or strata-engine/Qwen4-35B-A3B-Strata:Balanced).";
        };

        geometry = lib.mkOption {
          type = lib.types.str;
          default = "q4_lite";
          description = "Compile-time Strata kernel geometry (e.g. q4_lite, flash_next, q4_mid, q4_deep, q4_big).";
        };

        rocmGpuTargets = lib.mkOption {
          type = lib.types.str;
          default = hostProfile.targets;
          description = "HIP target architecture passed to CMAKE_HIP_ARCHITECTURES.";
        };

        hsaOverrideGfxVersion = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = hostProfile.hsaOverrideGfxVersion;
          description = "Optional HSA_OVERRIDE_GFX_VERSION passed to strata.service.";
        };

        hipVisibleDevices = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = hostProfile.hipVisibleDevices;
          description = "Optional HIP_VISIBLE_DEVICES passed to strata.service.";
        };

        host = lib.mkOption {
          type = lib.types.str;
          default = "127.0.0.1";
          description = "Bind address for Strata's OpenAI-compatible HTTP server.";
        };

        port = lib.mkOption {
          type = lib.types.port;
          default = 8080;
          description = "Port for Strata's OpenAI-compatible HTTP server.";
        };

        maxContext = lib.mkOption {
          type = lib.types.int;
          default = 32768;
          description = "Maximum context window (--max-context).";
        };

        prefill = lib.mkOption {
          type = lib.types.int;
          default = 4096;
          description = "Prefill chunk size (--prefill).";
        };

        kv = lib.mkOption {
          type = lib.types.str;
          default = "k8v4";
          description = "KV cache format (--kv: fp16, int8, fp8, k8v4, q4_0).";
        };

        spec = lib.mkOption {
          type = lib.types.int;
          default = 4;
          description = "Speculative / lookup draft length (--spec).";
        };

        vramReserveMib = lib.mkOption {
          type = lib.types.int;
          default = hostProfile.vramReserveMib;
          description = "VRAM kept free for MTP/desktop/compositor (--vram-reserve / --vram-reserve-mib).";
        };

        mtp = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Enable the MTP speculative draft sidecar when available.";
        };

        mmapExperts = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Use --experts-bin and --mmap-experts instead of pinning the expert arena in RAM.";
        };

        extraArgs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ "--kv-grow" ];
          description = "Extra CLI arguments appended to strata engine args.";
        };

        environment = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = hostProfile.env // {
            STRATA_ADAPT_OVERLAP = "1";
            STRATA_ENGINE_NICE = "0";
          };
          description = "Extra environment variables passed to strata.service.";
        };
      };

      config = lib.mkMerge [
        {
          services.strata.enable = lib.mkDefault true;
        }
        (lib.mkIf cfg.enable {
          persist.directories = [
            "/var/lib/strata"
            "/var/cache/strata"
          ];

          systemd.services.strata = {
            description = "Strata HIP LLM inference server";
            wantedBy = [ "multi-user.target" ];
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];

            environment =
              cfg.environment
              // {
                TMPDIR = "/var/lib/strata/tmp";
                XDG_STATE_HOME = "/var/lib/strata/state";
              }
              // lib.optionalAttrs (cfg.hsaOverrideGfxVersion != null) {
                HSA_OVERRIDE_GFX_VERSION = cfg.hsaOverrideGfxVersion;
              }
              // lib.optionalAttrs (cfg.hipVisibleDevices != null) {
                HIP_VISIBLE_DEVICES = cfg.hipVisibleDevices;
              };

            serviceConfig = {
              User = username;
              Group = "users";
              StateDirectory = "strata";
              CacheDirectory = "strata";
              WorkingDirectory = "/var/lib/strata";
              TimeoutStartSec = "infinity";
              Restart = "on-failure";
              RestartSec = 30;
              LimitMEMLOCK = "infinity";
              LimitCORE = 0;

              ExecStartPre = lib.escapeShellArgs ([ "${strataPreparePkg}/bin/strata-prepare" ] ++ prepareArgs);
              ExecStart = lib.escapeShellArgs [
                "${strataPkg}/bin/strata-server"
                "--engine"
                "strata"
                "--config"
                "/var/lib/strata/strata.json"
                "--host"
                cfg.host
                "--port"
                (toString cfg.port)
              ];
            };
          };
        })
      ];
    };
}
