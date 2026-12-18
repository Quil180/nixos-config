{ topConfig, ... }:
{
  configurations.nixos.snowflake.module =
    { pkgs, ... }:
    {
      imports = with topConfig.flake.nixosModules; [
        # --- Core System & Hardware ---
        workstation # shared personal-machine base (boot, users, nix, services)
        snowflake_hardware
        disko
        netbird_client
        # simple_disko
        # determinate
        persist
        # proxmox_vm

        # --- Hardware Support ---
        amd
        g14
        cardwire

        # --- Desktop Environments & Window Managers ---
        hyprland
        # cinnamon
        # dwm

        # --- Display Managers ---
        sddm
        # ly

        # --- System Services ---
        sound
        bluetooth
        # qt5
        # monitoring

        # --- Virtualization & Containers ---
        # virtualisation
        # winboat
        # docker

        # --- VPNs & Networking ---
        # hamachi
        # tailscale
        # zerotier

        # --- Applications & Gaming ---
        games
        # goverlay
        # kiwix
        # teamviewer
        # vncviewer

        # --- AI Services ---
        # hermes
        # ollama
        # llamacpp
        # strata
        # avalon
        # openwebui
        # openmuse
      ];

      networking = {
        hostName = "snowflake";
        networkmanager.wifi.powersave = true;
      };

      environment.systemPackages = [ pkgs.btop-rocm ];

      # Avalon A/B: serve freriadoc's hybrid 5-bit quant of the official Qwen4-35B-A3B (Avalon-only
      # IQ4K types, hc_ffn Q8_0) against the uncensored Q4_K_M; flip to "uncensored-q4" (the default)
      # to switch back. Shards live in the persisted /var/cache/avalon/avalon-iq4k/.
      # Option requires the `avalon` module import above -- comment it out too when disabling.
      # services.avalon.modelVariant = "uncensored-q4";

      # Strata settings, kept for switching back (enable `strata` above instead of `avalon`)
      # services.strata = {
      #   maxContext = 262144;
      #   basinkv = true;
      #   conversationCacheMib = 4096;
      #   extraArgs = [
      #     "--tail-skip"
      #     "6"
      #     "--defer-rank"
      #     "2"
      #     "--expert-swaps"
      #     "16"
      #     "--basinkv-index"
      #     "sphere"
      #     "--basinkv-kv-quant"
      #     "wht_int4"
      #   ];
      # };

      # Making it so that home is ACTUALLY wiped
      persist.wipeHome = true;

      system.stateVersion = "26.11"; # KEEP THIS THE SAME
    };

  # quil's home is built into this system: `upds` activates it, and there is
  # deliberately no standalone "quil@snowflake" home target.
  configurations.nixos.snowflake.integratedHome = true;

  # Host traits; read by shared modules as the `tags` specialArg.
  configurations.nixos.snowflake.tags = [
    "laptop"
    "asus"
    "personal"
  ];
}
