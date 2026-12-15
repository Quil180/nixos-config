# Ad-hoc ROCm/HIP environment for building and benchmarking PolyStrata
# against the Qwen4-35B-A3B GGUF cached under /var/cache/strata — the same
# snapshot avalon serves (see system/universal/services/avalon/avalon.nix);
# keep the two in sync.
{
  perSystem =
    { pkgs, ... }:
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

      qwen4Snapshot = "/var/cache/strata/hf/models--AtomicChat--Qwen4-35B-A3B-Uncensored-GGUF/snapshots/4facfd43a2c7e86ceca5197a7a20f86cee0939b5";
    in
    {
      devShells.strata-hip = pkgs.mkShell {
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
          qwen4_dir=${qwen4Snapshot}
          if [ -d "$qwen4_dir" ]; then
            export QWEN4_GGUF_SHARD1="$qwen4_dir/Qwen4-35B-A3B-Uncensored-AD-Q4_K_M-00001-of-00002.gguf"
            export QWEN4_GGUF_SHARD2="$qwen4_dir/Qwen4-35B-A3B-Uncensored-AD-Q4_K_M-00002-of-00002.gguf"
          fi
          echo "Strata HIP shell ready (gfx1030 via HSA_OVERRIDE_GFX_VERSION=$HSA_OVERRIDE_GFX_VERSION)."
          echo "  QWEN4_GGUF_SHARD1=''${QWEN4_GGUF_SHARD1:-not found}"
          echo "  QWEN4_GGUF_SHARD2=''${QWEN4_GGUF_SHARD2:-not found}"
        '';
      };
    };
}
