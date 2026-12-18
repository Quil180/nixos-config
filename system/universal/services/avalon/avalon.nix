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

      # Avalon's hybrid 5-bit quant of the official Qwen4-35B-A3B (freriadoc's IQ4K package), the A/B model
      # against the uncensored Q4_K_M: IQ4_K/IQ5_K/IQ6_K experts (Avalon-only types, ported from ik_llama.cpp)
      # in Avalon's packed per-layer layout, hc_ffn in Q8_0, the PLE table (part 3) in Q5_1. The MTP head is
      # the same file as mtpHead and the mmproj is shared; everything lives in the persisted cache directory.
      avalonDir = "/var/cache/avalon/avalon-iq4k";
      avalonBaseUrl = "https://huggingface.co/freriadoc/Qwen4-35B-A3B-Avalon-GGUF/resolve/main";
      avalonShards = [
        { name = "Qwen4-35B-A3B-Avalon-IQ4K-00001-of-00003.gguf"; sha256 = "c0303b387c21db53abca98002972ff951acb18919fa50de6d0b63192306ce43e"; }
        { name = "Qwen4-35B-A3B-Avalon-IQ4K-00002-of-00003.gguf"; sha256 = "3a9d43694553d5f8387c5371fbd3201884fb40743da6c96d79d4767cb62b9974"; }
        { name = "Qwen4-35B-A3B-Avalon-IQ4K-00003-of-00003.gguf"; sha256 = "64f04f06dd21fc75b09204a581c1026139f8cc99361e0a4e12ab426367155c8f"; }
      ];
      avalonModel = "${avalonDir}/${(lib.head avalonShards).name}";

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
        + lib.optionalString (cfg.modelVariant == "avalon-5bit") ''
          mkdir -p ${avalonDir}
        ''
        + lib.concatMapStringsSep "\n" (
          s: "fetch ${avalonDir}/${s.name} ${avalonBaseUrl}/${s.name} ${s.sha256}"
        ) (lib.optionals (cfg.modelVariant == "avalon-5bit") avalonShards)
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
        modelVariant = lib.mkOption {
          type = lib.types.enum [
            "uncensored-q4"
            "avalon-5bit"
          ];
          default = "uncensored-q4";
          description = "AtomicChat's uncensored Q4_K_M (the Strata download), or Avalon's hybrid 5-bit quant of the official model; a host can still pin `model` directly.";
        };
        model = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default =
            if cfg.modelVariant == "avalon-5bit" then avalonModel else hostProfile.model;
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

        # Avalon's AVALON_TUNE=1 sysctls: the experts are registered with the amdgpu driver, and kernel memory
        # compaction moves their pages, which suspends the GPU's queues until KFD remaps them (stalls of 0.5-2.5 s;
        # this host measured wait max 493 ms steady and 183 s warmup on the defaults). MemorySwapMax=0 stops
        # swapping, not compaction.
        boot.kernel.sysctl = {
          "vm.compaction_proactiveness" = 0;
          "vm.watermark_boost_factor" = 0;
          "vm.watermark_scale_factor" = 30;
        };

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
          # Ensure systemd stops avalon before unmounting /var/cache/strata when switching configs
          # (CacheDirectory only orders /var/cache/avalon).
          unitConfig.RequiresMountsFor = lib.optional (
            cfg.model != null && lib.hasPrefix "/var/cache/strata/" cfg.model
          ) "/var/cache/strata";
          environment = hostProfile.env // {
            # from Avalon's Qwen4 launcher
            GGML_CUDA_MOE_CACHE_MIN_EXPERT_KB = "256";
            # 2 MiB pages for the host expert region: the CPU's per-expert-row time drops ~2% (~0.5% of a step,
            # the fork's ABBA measurement). Off by default because huge pages make compaction stalls worse (each
            # moved 2 MiB page invalidates a registered range, KFD suspends the GPU to restore it) — safe only
            # with the vm.* sysctls above.
            GGML_CUDA_MOE_HUGE = "1";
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
                # ngram-simple feeds on the prompt's own repeats; the fork measures +1.4% over MTP alone on
                # short answers and more on code (tg-bench, tail skip on).
                "--spec-type"
                "ngram-simple,draft-mtp"
                # 6: the adaptive controller trims the draft per token (measured mean 3.21 of a cap of 4),
                # so the extra headroom costs nothing when acceptance is low.
                "--spec-draft-n-max"
                "6"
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
