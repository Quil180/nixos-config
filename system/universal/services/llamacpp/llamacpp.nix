_: {
  flake.nixosModules.llamacpp =
    {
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
          # 8 GiB VRAM: ~3.5 GiB trunk + k8v4 KV + ub512/draft-ub64 compute + 3840 MiB MoE cache (~234 MiB headroom)
          moeCacheMib = 3840;
          threads = 6;
          # Keep mmproj-BF16 on CPU so vision works without taking ~1.1 GiB VRAM from the MoE cache
          noMmprojOffload = true;
          env = {
            # RX 6800S identifies as gfx1032; force ROCm override to supported gfx1030
            HSA_OVERRIDE_GFX_VERSION = "10.3.0";
            HIP_VISIBLE_DEVICES = "0";
          };
        };
        moraine = {
          # RX 9070 XT (RDNA4, 16 GiB VRAM)
          targets = "gfx1201";
          moeCacheMib = 9216;
          threads = null;
          noMmprojOffload = false;
          env = { };
        };
      };
      hostProfile = rocmProfiles.${hostname} or rocmProfiles.snowflake;

      llamaCppRocm =
        ((pkgs.callPackage "${inputs.llama-cpp}/.devops/nix/scope.nix" { }).llama-cpp.override {
          useRocm = true;
          rocmGpuTargets = hostProfile.targets;
        }).overrideAttrs
          (old: {
            # Upstream's .devops/nix/package.nix sets GGML_NATIVE=OFF without CPU variants,
            # leaving CPU inference on baseline SSE2. Enable dynamic AVX2/FMA/Zen variants like nixpkgs.
            cmakeFlags = (old.cmakeFlags or [ ]) ++ [
              (lib.cmakeBool "GGML_CPU_ALL_VARIANTS" true)
              (lib.cmakeBool "GGML_BACKEND_DL" true)
              (lib.cmakeFeature "GGML_BACKEND_DIR" "${placeholder "out"}/bin")
            ];
          });
    in
    {
      # Stops llama-cpp while cardwire has the dGPU blocked (laptops only).
      imports = [ ./_gpu-coupling.nix ];

      # The model cache itself is LLAMA_CACHE under /home (below), which the
      # root wipe never touches.
      persist.directories = [
        "/var/lib/llama-cpp"
        "/var/cache/llama-cpp"
      ];

      services.llama-cpp = {
        enable = true;
        # Upstream llama.cpp (nixpkgs lags behind recent models like Qwen4),
        # ROCm build targeted specifically for the G14's RX 6800S GPU.
        package = llamaCppRocm;
        settings = {
          hf-repo = "unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M";
          # hf-repo = "huihui-ai/Huihui-Qwen3.6-35B-A3B-Claude-4.7-Opus-abliterated-MTP-GGUF:Q4_K";

          # memory management & MoE GPU cache
          load-mode = "mmap";
          lazy-mode = "on";
          cpu-moe = true;
          moe-cache-mib = hostProfile.moeCacheMib;
          moe-cache-cpu-share = 0.1;
          cache-type-k = "q8_0";
          cache-type-v = "q4_0";
          spec-draft-type-k = "q8_0";
          spec-draft-type-v = "q4_0";
          flash-attn = "on";
          parallel = 1;
          batch-size = 2048;
          ubatch-size = 512;
          spec-draft-n-ubatch = 64;
          checkpoint-min-step = 512;
          cache-reuse = 256;
          # Temperature and other settings
          temp = 1.0;
          top-p = 0.95;
          top-k = 20;
          min-p = 0.0;
          presence-penalty = 0.0;
          repeat-penalty = 1.0;
          # Multi Token Prediction (n-max = 1 avoids extra MoE cache misses per step)
          spec-type = "draft-mtp";
          spec-draft-n-max = 1;
          # Reasoning maxes
          reasoning-format = "auto";
          reasoning-budget = 262144;
          predict = 393216;
          # context (32k + k8v4 frees ~1.1 GiB VRAM for the MoE GPU cache)
          ctx-size = 32768;
        }
        // lib.optionalAttrs (hostProfile.threads != null) {
          inherit (hostProfile) threads;
        }
        // lib.optionalAttrs hostProfile.noMmprojOffload {
          no-mmproj-offload = true;
        };
      };

      systemd.services.llama-cpp = {
        environment = hostProfile.env // {
          LLAMA_CACHE = "/home/${username}/Documents/llama.cpp";
        };
        serviceConfig = {
          User = username;
          Group = "users";
          DynamicUser = lib.mkForce false;
          ProtectHome = lib.mkForce false;
          LimitMEMLOCK = "infinity";
          LimitCORE = 0;
        };
      };
    };
}
