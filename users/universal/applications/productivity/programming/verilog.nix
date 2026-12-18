_: {
  # SystemVerilog-native digital design suite.
  #
  # Flow: SV source -> verible (lint/format) -> slang (parse/lint) ->
  # yosys read_slang (sv-elab built into yosys since 0.67; `sn` dumps
  # standalone netlists) -> sby (formal: BMC / k-induction / cover; engines
  # smtbmc, abc, avy, aiger, btormc) -> iverilog (event-driven sim, fed
  # sv2v-converted output) -> librelane + ciel (RTL-to-GDSII; sky130A/B and
  # gf180mcuD PDKs downloaded on demand) with openroad / magic-vlsi / netgen /
  # klayout for P&R, extraction and signoff.
  #
  # No verilator: event-driven simulation is iverilog on sv2v output;
  # assertion-driven "simulation" is sby.
  #
  # Optional add-on (not in nixpkgs): the OSS CAD Suite tarball
  # (YosysHQ/oss-cad-suite-build) for eqy, pono, rIC3, suprove, sby-gui,
  # symfpu, nextpnr and FPGA bitstream tooling.
  flake.homeModules.verilog =
    { pkgs, ... }:
    let
      # Prebuilt upstream release binaries; neither builds in nixpkgs.
      # sv2v is dynamically linked against libgmp; slang against glibc only.
      sv2v = pkgs.stdenv.mkDerivation {
        pname = "sv2v";
        version = "0.0.13";

        src = pkgs.fetchurl {
          url = "https://github.com/zachjs/sv2v/releases/download/v0.0.13/sv2v-Linux.zip";
          hash = "sha256-VSeZodds0Xe5tMxjo+d4I6PSputOwAZWkoir7/KOH/g=";
        };

        nativeBuildInputs = [
          pkgs.unzip
          pkgs.autoPatchelfHook
        ];

        buildInputs = [ pkgs.gmp ];

        sourceRoot = "sv2v-Linux";

        installPhase = ''
          runHook preInstall
          install -Dm755 sv2v -t $out/bin
          runHook postInstall
        '';
      };

      slang = pkgs.stdenv.mkDerivation {
        pname = "slang";
        version = "12.2";

        src = pkgs.fetchurl {
          url = "https://github.com/MikePopoloski/slang/releases/download/v12.2/slang-linux-x86_64.tar.gz";
          hash = "sha256-URWi22oS+gqVNalcU22Mo94KsMUUnHZo2JjUdYzBl9c=";
        };

        # The release tarball is a bare `slang` binary at the root.
        sourceRoot = ".";

        installPhase = ''
          runHook preInstall
          install -Dm755 slang -t $out/bin
          runHook postInstall
        '';
      };
    in
    {
      home.packages = with pkgs; [
        # SystemVerilog language services
        slang # IEEE 1800-2023 parser/linter (shadows nixpkgs' jed s-lang)
        verible # verible-verilog-lint, verible-verilog-format
        sv2v # SystemVerilog -> Verilog-2005 for iverilog

        # Synthesis
        yosys # 0.71: sv-elab built in (read_slang), `sn` netlist driver,
        # yosys-abc, yosys-smtbmc, yosys-witness

        # Simulation / test
        iverilog # event-driven simulator (SV input via sv2v)
        ghdl # VHDL simulation
        gtkwave # waveform viewer
        surfer # waveform viewer

        # Formal verification
        sby # BMC / k-induction / cover; yosys+aiger+btorsim paths baked in
        btor2tools # btormc / btorsim for the btor engine
        avy # interpolating PDR engine
        aiger # AIGER tools + aigbmc engine
        bitwuzla # SMT solver
        yices # SMT solver (yosys-smtbmc default)
        z3 # SMT solver
        cvc5 # SMT solver
        mcy # mutation coverage

        # ASIC back-end: RTL-to-GDSII
        librelane # flow + ciel PDK manager (sky130A/B, gf180mcuD)
        openroad # place & route + OpenSTA timing signoff
        magic-vlsi # DRC, parasitic extraction, LVS netlists
        netgen # LVS
        klayout # GDS/OASIS streamout, DRC/LVS decks, metal fill
      ];

      home.shellAliases = {
        vivado = "nix run gitlab:doronbehar/nix-xilinx#vivado";
      };
    };
}