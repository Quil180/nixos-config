_: {
  # Avalon (freriadoc/Avalon): llama.cpp fork with a GPU expert cache for MoE models, experts in RAM.
  # Alternative to `strata` for Qwen4-35B-A3B; both default to port 8080, so enable one of them per host.
  flake.nixosModules.avalon =
    {
      config,
      pkgs,
      lib,
      hostname,
      inputs,
      username,
      ...
    }:
    let
      rocmProfiles = {
        snowflake = {
          targets = "gfx1030";
          # 8 GiB VRAM: 262144 fails to load (out of VRAM, measured 2026-12-14); 131072 loads with ~2400 experts cached.
          contextSize = 131072;
          # The existing Strata download: Avalon loads the stock two-shard GGUF as it is.
          model = "/var/cache/strata/hf/models--AtomicChat--Qwen4-35B-A3B-Uncensored-GGUF/snapshots/4facfd43a2c7e86ceca5197a7a20f86cee0939b5/Qwen4-35B-A3B-Uncensored-AD-Q4_K_M-00001-of-00002.gguf";
          # VRAM is full at this context (7.9 of 8.0 GiB, measured 2026-12-15): the image projector runs on the CPU
          mmprojOffload = false;
          env = {
            # RX 6700S identifies as gfx1032; run it as the supported gfx1030
            HSA_OVERRIDE_GFX_VERSION = "10.3.0";
            HIP_VISIBLE_DEVICES = "0";
            # HIP's default of 4 stream queues gives the server 9 GPU queues, and its lazy kernel loads then
            # hang for seconds to minutes on a queue that never runs (GPU idle). 3 (7 queues) never stalled;
            # 1-2 are also stall-free but read prompts ~20% slower. Measured 2026-12-14.
            GPU_MAX_HW_QUEUES = "3";
          };
        };
        moraine = {
          # RX 9070 XT (RDNA4, 16 GiB VRAM)
          targets = "gfx1201";
          contextSize = 262144;
          model = null;
          mmprojOffload = true;
          env = { };
        };
      };
      hostProfile = rocmProfiles.${hostname} or rocmProfiles.snowflake;
      cfg = config.services.avalon;

      package = import ./_package.nix {
        inherit pkgs lib inputs;
        rocmGpuTargets = hostProfile.targets;
      };

      # Avalon's MTP draft head for Qwen4-35B-A3B (0.86 GiB), fetched once into the cache directory.
      mtpUrl = "https://huggingface.co/freriadoc/Qwen4-35B-A3B-Avalon-GGUF/resolve/main/MTP/mtp-Qwen4-35B-A3B-shared-Q8_0.gguf";
      mtpSha256 = "f2dfb3d4d82b4c588977668d2aad666499a03c26b95282608bf66489fd3d78a3";
      mtpHead = "/var/cache/avalon/mtp-Qwen4-35B-A3B-shared-Q8_0.gguf";

      # The image projector (0.84 GiB) from the model's own repository, for image and PDF-page input.
      mmprojUrl = "https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF/resolve/main/mmproj-Qwen4-35B-A3B-BF16.gguf";
      mmprojSha256 = "50f12922161be273b5c369663863f9e6f9d64023eaabc367905154fa5a8a7ae1";
      mmproj = "/var/cache/avalon/mmproj-Qwen4-35B-A3B-BF16.gguf";

      fetchFiles = pkgs.writeShellApplication {
        name = "avalon-fetch-files";
        runtimeInputs = with pkgs; [
          coreutils
          curl
        ];
        text = ''
          fetch() {
            if [ ! -f "$1" ]; then
              curl -fL --retry 5 -C - -o "$1.part" "$2"
              echo "$3  $1.part" | sha256sum -c --quiet -
              mv "$1.part" "$1"
            fi
          }
          fetch ${mtpHead} ${mtpUrl} ${mtpSha256}
        ''
        + lib.optionalString cfg.vision ''
          fetch ${mmproj} ${mmprojUrl} ${mmprojSha256}
        '';
      };
    in
    {
      options.services.avalon = {
        host = lib.mkOption {
          type = lib.types.str;
          default = "127.0.0.1";
        };
        port = lib.mkOption {
          type = lib.types.port;
          default = 8080;
        };
        model = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = hostProfile.model;
          description = "First shard of the Qwen4-35B-A3B GGUF (a stock GGUF or Avalon's own).";
        };
        contextSize = lib.mkOption {
          type = lib.types.ints.positive;
          default = hostProfile.contextSize;
        };
        draftVocab = lib.mkOption {
          type = lib.types.enum [
            "en"
            "en-fr"
            "fr"
            "latin"
            "cjk"
            "cyrillic"
            "arabic"
            "full"
          ];
          default = "en";
          description = "Tokens the MTP draft may propose; a smaller list makes each draft step faster.";
        };
        vision = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Load the image projector, so that requests may carry images.";
        };
        extraArgs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
      };

      config = {
        assertions = [
          {
            assertion = cfg.model != null;
            message = "services.avalon.model must point at the first shard of a Qwen4-35B-A3B GGUF";
          }
        ];

        environment.systemPackages = [ package ];

        persist.directories = [
          "/var/cache/avalon"
        ]
        # The model lives in Strata's download cache: keep it across the root wipe while `strata` is off.
        ++ lib.optional (
          cfg.model != null
          && lib.hasPrefix "/var/cache/strata/" cfg.model
          && !(config.services.strata.enable or false)
        ) "/var/cache/strata";

        systemd.services.avalon = {
          description = "Avalon inference server (Qwen4-35B-A3B)";
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          environment = hostProfile.env // {
            # from Avalon's Qwen4 launcher
            GGML_CUDA_MOE_CACHE_MIN_EXPERT_KB = "256";
          };
          serviceConfig = {
            ExecStartPre = lib.getExe fetchFiles;
            ExecStart = lib.escapeShellArgs (
              [
                "${package}/bin/llama-server"
                "-m"
                cfg.model
                "-c"
                (toString cfg.contextSize)
                # 4096-token prompt batches: the launcher's 32768 is sized for 20 GB cards
                "-b"
                "4096"
                "-ub"
                "4096"
                "-fa"
                "on"
                "-ctk"
                "q8_0"
                "-ctv"
                "q4_0"
                "--jinja"
                "--parallel"
                "1"
                "-md"
                mtpHead
                "--spec-type"
                "draft-mtp"
                "--spec-draft-n-max"
                "4"
                "-ubd"
                "1024"
                "-ctkd"
                "q8_0"
                "-ctvd"
                "q8_0"
                "--host"
                cfg.host
                "--port"
                (toString cfg.port)
              ]
              ++ lib.optionals (cfg.draftVocab != "full") [
                "--spec-draft-vocab"
                "${package}/share/avalon/draft-vocab/${cfg.draftVocab}.bin"
              ]
              ++ lib.optionals cfg.vision (
                [
                  "--mmproj"
                  mmproj
                ]
                ++ lib.optional (!hostProfile.mmprojOffload) "--no-mmproj-offload"
              )
              ++ cfg.extraArgs
            );
            User = username;
            Group = "users";
            CacheDirectory = "avalon";
            # as the upstream launcher: the experts and the GPU's host buffers are never swapped
            MemorySwapMax = 0;
            LimitMEMLOCK = "infinity";
            LimitCORE = 0;
            TimeoutStartSec = "30min";
            Restart = "on-failure";
            RestartSec = 10;
          };
        };
      };
    };
}
