# vdirsyncer-sync — syncs calendars and tasks with Nextcloud on a timer.
#
# How it works:
#   1. A timer runs a sync every 15 minutes (see `interval`).
#   2. Each run first looks for new calendars (`autoDiscover`), then syncs
#      them one at a time (`sequential`).
#   3. Results go to the journal under the tag matrix-vdirsyncer-sync.
#   4. Needs the vdirsyncer app imported (modules/home-manager/apps/vdirsyncer).
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/vdirsyncer-sync ];
{ config, options, pkgs, lib, hostName, ... }:
let
  cfg = config.services.vdirsyncer-sync;
  vdirsyncerCfg = config.programs.vdirsyncer;
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
  pause = import ../../helpers/sync-pause-helper.nix { };
  dataSaverCheck = (import ../../helpers/mobile-data-helper.nix { inherit lib; }).dataSaverCheck hostName;
  runner = printer.mkApp {
    name = "vdirsyncer-sync-run";
    description = "One vdirsyncer discover+sync run.";
    usage = "vdirsyncer-sync-run   (run by vdirsyncer-sync.timer)";
    runtimeInputs = [ vdirsyncerCfg.package ] ++ (with pkgs; [ coreutils util-linux jq gnugrep findutils ])
      ++ lib.optionals (dataSaverCheck != "") (with pkgs; [ gawk networkmanager openssh ]);
    text = ''
      # Started by its unit, with no arguments. Asked for help, it says what
      # it is instead of syncing.
      if help_wanted "$@"; then help_output; exit 0; fi

      log() {
        log_output --journal --tag matrix-vdirsyncer-sync \
          --service vdirsyncer-sync --command run --status "$1" --log "$2"
      }
      # Paused by `matrix sync pause` (sync-pause-helper.nix): nothing until
      # `matrix sync resume`.
      if ${pause.check}; then
        log warn "skipped: syncing is paused (matrix sync resume starts it again)"
        exit 0
      fi
      ${dataSaverCheck}
      if [ -n "${cfg.requireMount}" ] && ! mountpoint -q "${cfg.requireMount}"; then
        log fail "${cfg.requireMount} is not mounted; refusing to run"
        exit 1
      fi
      log started "beginning"
      ${lib.optionalString cfg.autoDiscover ''
        # discover prompts "Should vdirsyncer attempt to create it? [y/N]"
        # for any remote collection with no local match yet; `yes` answers
        # every such prompt. But when discover finishes and closes stdin,
        # `yes` is killed by SIGPIPE — a non-zero exit — and with
        # pipefail on, that trips `set -e` even though discover itself
        # succeeded. Pipefail off for just this line so only discover's
        # own exit code decides whether the script continues.
        # Its "yes: standard output: Broken pipe" is that same SIGPIPE, not
        # an error, so it is kept out of the journal.
        set +o pipefail
        yes 2> /dev/null | vdirsyncer discover nextcloud_calendar
        set -o pipefail
      ''}
      ${if cfg.sequential then ''
        # One collection per process, deliberately. vdirsyncer 0.20 has no
        # concurrency setting at all — the async rewrite dropped max_workers,
        # status_path is now the only [general] key — and it asyncio.gathers
        # every collection at once over a connector hardcoded to
        # limit_per_host=16. Nextcloud behind Apache/mod_php drops the surplus
        # connections, so a run fails with "Server disconnected" for a
        # different random subset of collections every time. Nothing reports
        # the vdir as stale afterwards: khal and todoman just keep showing the
        # last good copy, which is the failure mode this guards against.
        status_file="${vdirsyncerCfg.statePath}/nextcloud_calendar.collections"
        failed=0
        total=0
        # Why a collection failed, in plain words, from vdirsyncer's own
        # "error:" line (its output still goes to the journal as it is).
        why() {
          local collection="$1" out="$2" line dir items name
          line="$(printf '%s\n' "$out" | grep -m1 '^error:' || true)"
          dir="${vdirsyncerCfg.calendarPath}/$collection"
          name="$collection"
          [ -r "$dir/displayname" ] && name="$(head -n1 "$dir/displayname") ($collection)"
          case "$line" in
            *'nextcloud_remote/'*'was completely emptied'*)
              # vdirsyncer's guard: one side lost every item at once. It will
              # not delete the other side's copies on its own, so it stops
              # here on every run until someone decides.
              items="$(find "$dir" -maxdepth 1 -type f \( -name '*.ics' -o -name '*.vcf' \) 2> /dev/null | wc -l)"
              printf '%s' "calendar $name is empty on Nextcloud but still has $items item(s) here; it is not synced until you choose: vdirsyncer sync --force-delete nextcloud_calendar/$collection deletes them here too, or rm ${vdirsyncerCfg.statePath}/nextcloud_calendar/$collection.* uploads them back"
              ;;
            *'nextcloud_local/'*'was completely emptied'*)
              printf '%s' "calendar $name is empty on this machine but not on Nextcloud; it is not synced until you choose: vdirsyncer sync --force-delete nextcloud_calendar/$collection deletes them on Nextcloud too, or rm ${vdirsyncerCfg.statePath}/nextcloud_calendar/$collection.* downloads them again"
              ;;
            ?*) printf '%s' "calendar $name failed: ''${line#error: }" ;;
            *) printf '%s' "calendar $name failed (see journalctl --user -u vdirsyncer-sync)" ;;
          esac
        }
        if [ -r "$status_file" ]; then
          while IFS= read -r collection; do
            [ -n "$collection" ] || continue
            total=$((total + 1))
            if ! out="$(vdirsyncer sync "nextcloud_calendar/$collection" 2>&1)"; then
              printf '%s\n' "$out" >&2
              # Keep going: one collection refusing to sync is not a reason to
              # leave the other nine stale.
              log fail "$(why "$collection" "$out")"
              failed=$((failed + 1))
            else
              printf '%s\n' "$out" >&2
            fi
          done < <(jq -r '.collections[][0]' "$status_file")
        else
          log fail "no discovered collections at $status_file; falling back to one parallel run"
          vdirsyncer sync
        fi
        if [ "$failed" -ne 0 ]; then
          log fail "$failed of $total calendar(s) did not sync; the others did"
          exit 1
        fi
      '' else ''
        vdirsyncer sync
      ''}
      log success "done"
    '';
  };
in
{
  options.services.vdirsyncer-sync = {
    interval = lib.mkOption {
      type = lib.types.str;
      default = "*:0/15";
      description = "How often to run, as a systemd OnCalendar= expression.";
    };
    autoDiscover = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run vdirsyncer discover before every sync.";
    };
    sequential = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Sync one calendar at a time instead of all at once.
        On by default: vdirsyncer 0.20 cannot limit its own connections, and
        a server that drops the extra ones leaves some calendars silently
        stale. Turn off only for a server that handles the parallel load.
      '';
    };
    requireMount = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "A path that must be mounted before a sync runs. Empty: no check.";
    };
    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "${config.xdg.dataHome}/vdirsyncer";
      description = ''
        Folder created (mode 750) for vdirsyncer's data.
        The sync state itself goes to programs.vdirsyncer.statePath,
        which is inside this folder by default.
      '';
    };
  };
  config = {
    assertions = [{
      assertion = lib.hasAttrByPath [ "programs" "vdirsyncer" "calendarPath" ] options;
      message = "services.vdirsyncer-sync needs the vdirsyncer app: import modules/home-manager/apps/vdirsyncer in the host's home-manager.users.<user>.";
    }];
    home.activation.vdirsyncerSyncDataDir =
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        $DRY_RUN_CMD install -dm750 "${cfg.dataPath}"
      '';
    systemd.user.services.vdirsyncer-sync = {
      Unit.Description = "vdirsyncer-sync";
      Service = {
        Type = "oneshot";
        ExecStart = "${runner}/bin/vdirsyncer-sync-run";
        SyslogIdentifier = "matrix-vdirsyncer-sync";
      };
    };
    systemd.user.timers.vdirsyncer-sync = {
      Unit.Description = "Run vdirsyncer-sync periodically";
      Timer = {
        OnCalendar = cfg.interval;
        Persistent = true;
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
