_: {
  flake.homeModules.oh-my-pi =
    {
      inputs,
      ...
    }:
    {
      imports = [ inputs.oh-my-pi.homeManagerModules.default ];

      persist.directories = [ ".omp" ];

      # Leave programs.omp.settings unset so oh-my-pi can manage
      # ~/.omp/agent/config.yml interactively without home-manager overwriting it
      # on every switch.
      programs.omp.enable = true;
    };
}
