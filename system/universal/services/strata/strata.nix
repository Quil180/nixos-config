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
          threads = 8;
          env = {
            STRATA_ARENA_PIN_GIB = "16";
            STRATA_QWEN4_DRAFT_HEAD_Q4 = "1";
            STRATA_QWEN4_DRAFT_VOCAB_FILE = "${strataPkg}/share/strata/terminal/data/draft_vocab.bin";
            STRATA_B6_MMVQ_ROWS = "2";
            STRATA_POLY_GR_FAST = "1";
            STRATA_TSUM = "1";
            STRATA_POLY_PIN_WORKERS = "auto";
            # CPU expert workers spin this long before sleeping, bridging GPU layer/verify gaps.
            # Measured 2026-12-12: decode +7-11% vs 0 (Linux default); 600/4000 us were slower.
            STRATA_POLY_CPU_SPIN_US = "1500";
            STRATA_TRACE_EVENTS = "1";
          };
        };
        moraine = {
          targets = "gfx1201";
          hsaOverrideGfxVersion = null;
          hipVisibleDevices = null;
          vramReserveMib = 1024;
          threads = null;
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
        pname = "polystrata-hip";
        version = inputs.strata.shortRev or "unstable";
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

        patches = [ ./patches/0001-hip-flash256-attend-batch.patch ];

        # On Nixpkgs, hipblas lives in a separate store path from clr/hip::host;
        # strata_poly_mmq includes hipblas via hip_compat/cublas_v2.h without linking it.
        postPatch = ''
          substituteInPlace engine/cmake/strata_poly.cmake \
            --replace-fail \
              'target_link_libraries(strata_poly_mmq PUBLIC strata_kernels ''${_strata_gpu_runtime_target})' \
              'target_link_libraries(strata_poly_mmq PUBLIC strata_kernels ''${_strata_gpu_runtime_target} ''${_strata_gpu_blas_target})'
        '';

        cmakeFlags = [
          (lib.cmakeFeature "CMAKE_BUILD_TYPE" "Release")
          (lib.cmakeBool "STRATA_ENABLE_HIP" true)
          (lib.cmakeBool "STRATA_ENABLE_CUDA" false)
          (lib.cmakeBool "STRATA_BUILD_TESTS" false)
          (lib.cmakeBool "STRATA_BUILD_POLY" true)
          (lib.cmakeFeature "CMAKE_HIP_ARCHITECTURES" cfg.rocmGpuTargets)
          (lib.cmakeFeature "CMAKE_HIP_COMPILER" "${pkgs.rocmPackages.clr.hipClangPath}/clang++")
        ];

        ninjaFlags = [
          "strata-poly"
          "strata-device"
        ];

        installPhase = ''
          runHook preInstall

          mkdir -p $out/bin $out/share/strata
          install -m 755 strata-poly strata-device $out/bin/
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

      strataProfilePkg =
        pkgs.runCommand "strata-profile"
          {
            nativeBuildInputs = [ pkgs.makeWrapper ];
          }
          ''
            mkdir -p $out/bin $out/share/strata
            cp ${./_profile.py} $out/share/strata/profile.py
            makeWrapper ${pkgs.python3}/bin/python3 $out/bin/strata-profile \
              --add-flags "$out/share/strata/profile.py"
          '';

      prepareArgs = [
        "--hf-repo"
        cfg.hfRepo
        "--cache-dir"
        "/var/cache/strata"
        "--state-dir"
        "/var/lib/strata"
        "--strata-poly-bin"
        "${strataPkg}/bin/strata-poly"
        "--tools-dir"
        "${strataPkg}/share/strata/terminal/tools"
        "--max-context"
        (toString cfg.maxContext)
        "--kv"
        cfg.kv
        "--vram-reserve-mib"
        (toString cfg.vramReserveMib)
      ]
      ++ lib.optional (cfg.threads != null) "--threads=${toString cfg.threads}"
      ++ lib.optional cfg.basinkv "--basinkv"
      ++ lib.optional cfg.vramPool "--vram-pool"
      ++ lib.optional cfg.coldLut "--cold-lut"
      ++ lib.optional cfg.coldQ2Lut "--cold-q2-lut"
      ++ lib.optional (cfg.ramExpertsMib != null) "--ram-experts-mib=${toString cfg.ramExpertsMib}"
      ++ lib.optional (
        cfg.conversationCacheMib != null
      ) "--conversation-cache-mib=${toString cfg.conversationCacheMib}"
      ++ lib.optional (!cfg.mtp && !cfg.dflash2) "--no-mtp"
      ++ lib.optional cfg.dflash2 "--dflash2-repo=${cfg.dflash2Repo}"
      ++ map (a: "--extra-arg=${a}") cfg.extraArgs;
    in
    {
      # Stops strata while cardwire has the dGPU blocked (laptops only).
      imports = [ ./_gpu-coupling.nix ];

      options.services.strata = {
        enable = lib.mkEnableOption "PolyStrata HIP LLM inference server";

        hfRepo = lib.mkOption {
          type = lib.types.str;
          default = "AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF:Q4_K_M";
          description = "Hugging Face repo and optional :quant selector (e.g. unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_XL) or local GGUF path.";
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
          description = "Bind address for PolyStrata's OpenAI/Anthropic-compatible HTTP server.";
        };

        port = lib.mkOption {
          type = lib.types.port;
          default = 8080;
          description = "Port for PolyStrata's OpenAI/Anthropic-compatible HTTP server.";
        };

        maxContext = lib.mkOption {
          type = lib.types.int;
          default = 32768;
          description = "Maximum context window (--max-context).";
        };

        kv = lib.mkOption {
          type = lib.types.str;
          default = "q8_0";
          description = "KV cache format (--kv: fp16, q8_0, q4_0). Ignored when basinkv is enabled.";
        };

        threads = lib.mkOption {
          type = lib.types.nullOr lib.types.int;
          default = hostProfile.threads;
          description = "Optional CPU worker thread count (--threads).";
        };

        vramReserveMib = lib.mkOption {
          type = lib.types.int;
          default = hostProfile.vramReserveMib;
          description = "VRAM kept free for desktop/compositor/workspace (--vram-reserve-mib).";
        };

        mtp = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Enable embedded MTP or standalone mtp-*.gguf speculative drafting (when false, passes --no-draft).";
        };

        dflash2 = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Enable Qwen4 DFlash2 block-diffusion speculative drafting (--draft-model) instead of MTP.";
        };

        dflash2Repo = lib.mkOption {
          type = lib.types.str;
          default = "RadixArk/Qwen4-35B-A3B-Dflash2";
          description = "Hugging Face repo (with config.json + model.safetensors) or local directory/safetensors path for DFlash2.";
        };

        basinkv = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Enable BasinKV sparse KV offload (--basinkv) for long contexts at flat VRAM.";
        };

        vramPool = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Use --vram-pool to share VRAM dynamically between KV and experts without ROCm unmap leaks.";
        };

        coldLut = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Enable --cold-lut to pack cold CPU experts into 4-bit T-MAC lookup tables in RAM.";
        };

        coldQ2Lut = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Enable --cold-q2-lut to compress cold CPU experts in RAM (useful on 8 GiB VRAM / 32-38 GiB RAM hosts).";
        };

        ramExpertsMib = lib.mkOption {
          type = lib.types.nullOr lib.types.int;
          default = null;
          description = "Optional --ram-experts-mib budget for resident CPU experts (-1 keeps all mapped).";
        };

        conversationCacheMib = lib.mkOption {
          type = lib.types.nullOr (
            lib.types.either lib.types.int (
              lib.types.enum [
                "auto"
              ]
            )
          );
          default = null;
          description = "Optional RAM budget in MiB (or \"auto\") for parked conversations (--conversation-cache-mib).";
        };

        extraArgs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Extra CLI arguments appended to strata-poly engine args.";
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
          environment.systemPackages = [ strataProfilePkg ];

          persist.directories = [
            "/var/lib/strata"
            "/var/cache/strata"
          ];

          systemd.services.strata = {
            description = "PolyStrata HIP LLM inference server";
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
