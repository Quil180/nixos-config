# Avalon (freriadoc/Avalon): a llama.cpp fork tuned for MoE models on one consumer GPU with the experts in RAM.
# Built from the fork's own .devops/nix packaging with ROCm for one GPU target. Plain function, called by avalon.nix
# (the leading underscore keeps import-tree from loading it as a flake-parts module).
{
  pkgs,
  lib,
  inputs,
  rocmGpuTargets,
}:
((pkgs.callPackage "${inputs.avalon}/.devops/nix/scope.nix" { }).llama-cpp.override {
  useRocm = true;
  inherit rocmGpuTargets;
}).overrideAttrs
  (old: {
    pname = "avalon";
    # The fork's package.nix sets GGML_NATIVE=OFF, which leaves the CPU side (missed experts, MTP head) on
    # baseline SSE. Avalon's installer builds natively; every host here has AVX2/FMA, so turn those on.
    cmakeFlags = (old.cmakeFlags or [ ]) ++ [
      (lib.cmakeBool "GGML_AVX" true)
      (lib.cmakeBool "GGML_AVX2" true)
      (lib.cmakeBool "GGML_FMA" true)
      (lib.cmakeBool "GGML_F16C" true)
      (lib.cmakeBool "GGML_BMI2" true)
    ];
    # The MTP draft vocabularies the launcher passes with --spec-draft-vocab.
    postInstall = (old.postInstall or "") + ''
      mkdir -p $out/share/avalon
      cp -r ${inputs.avalon}/data/draft-vocab $out/share/avalon/draft-vocab
    '';
  })
