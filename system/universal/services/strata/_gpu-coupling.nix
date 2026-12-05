# Plain NixOS module, imported only by `strata` (the leading underscore
# keeps import-tree from loading it as a flake-parts module).
{
  config,
  lib,
  pkgs,
  tags,
  ...
}:
let
  # Ties strata to cardwire's GPU mode: while the dGPU is blocked
  # (integrated) strata is stopped, and it comes back once the dGPU is
  # available again (hybrid/manual/smart).
  coupling = pkgs.writeShellApplication {
    name = "strata-gpu-coupling";
    runtimeInputs = with pkgs; [
      coreutils
      gawk
      systemd
    ];
    text = ''
      BUS=org.opengamingcollective.cardwire
      OBJ=/org/opengamingcollective/cardwire
      IFACE=org.opengamingcollective.cardwire.Mode
      FLAG=/run/strata-gpu-coupling/gpu-blocked
      UNIT=strata.service
      POLL=30

      log() { printf 'strata-gpu-coupling: %s\n' "$*" >&2; }

      mode_now() {
        busctl get-property "$BUS" "$OBJ" "$IFACE" Mode 2>/dev/null | awk 'NR == 1 { print $2 }'
      }

      apply() {
        case "$1" in
          0)
            mkdir -p "$(dirname "$FLAG")"
            [ -e "$FLAG" ] || : > "$FLAG"
            if systemctl is-active --quiet "$UNIT"; then
              log "mode=integrated ($2): stopping $UNIT, dGPU is blocked"
              systemctl stop "$UNIT"
            fi
            ;;
          1 | 2 | 3)
            rm -f "$FLAG"
            if [ "$2" = change ] && ! systemctl is-active --quiet "$UNIT"; then
              log "mode=$1 ($2): starting $UNIT, dGPU is available"
              systemctl start --no-block "$UNIT"
            fi
            ;;
          *)
            log "cardwire mode unreadable, leaving $UNIT alone"
            ;;
        esac
      }

      reconcile() {
        local mode
        mode="$(mode_now || true)"
        if [ -z "$mode" ]; then
          log "cardwire mode unreadable, leaving $UNIT alone"
          return 0
        fi
        apply "$mode" "$1"
      }

      watch() {
        local last mode started
        last=""
        while :; do
          mode="$(mode_now || true)"
          if [ -n "$mode" ] && [ "$mode" != "$last" ]; then
            apply "$mode" change
            last="$mode"
          fi
          started=$SECONDS
          while IFS= read -r _; do
            :
          done < <(timeout "$POLL" busctl monitor --json=short \
            --match="type='signal',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged',arg0='$IFACE'" 2>/dev/null || true)
          if [ $((SECONDS - started)) -lt 5 ]; then
            sleep 2
          fi
        done
      }

      if [ "$#" -eq 0 ]; then
        echo "usage: strata-gpu-coupling --once|--watch" >&2
        exit 2
      fi

      case "$1" in
        --once) reconcile initial ;;
        --watch) watch ;;
        *)
          echo "usage: strata-gpu-coupling --once|--watch" >&2
          exit 2
          ;;
      esac
    '';
  };
in
lib.mkIf
  (builtins.elem "laptop" tags && config.services.cardwired.enable && config.services.strata.enable)
  {
    systemd.services.strata-gpu-coupling = {
      description = "Stop strata while cardwire has the dGPU blocked";
      wantedBy = [ "multi-user.target" ];
      after = [ "cardwired.service" ];
      before = [ "strata.service" ];
      serviceConfig = {
        Type = "simple";
        ExecStartPre = "${coupling}/bin/strata-gpu-coupling --once";
        ExecStart = "${coupling}/bin/strata-gpu-coupling --watch";
        Restart = "always";
        RestartSec = 5;
        RuntimeDirectory = "strata-gpu-coupling";
        RuntimeDirectoryMode = "0755";
      };
    };

    systemd.services.strata.unitConfig.ConditionPathExists = "!/run/strata-gpu-coupling/gpu-blocked";
  }
