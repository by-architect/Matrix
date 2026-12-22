# music-sync — copies new Deemix downloads to the phone over SSH. Unused.
#
# Sorts each new song into Artists/<artist>/<album>, copies it to the phone
# (Termux), and queues it for a 5-minute retry timer when the phone is away.
# Nothing imports this file, and it still reads services.deemix.musicPath.
{ config, pkgs, lib, ... }:

let
  cfg = config.services.deemix.musicSync;
  private = import ../../../matrix/helpers/private-settings.nix { };

  musicDir = config.services.deemix.musicPath;
  queueFile = "/home/${config.services.deemix.user}/.local/share/music-sync/queue";
  phoneUser = private.services.phoneUser;  # Termux user
  phoneIP = cfg.phoneAddress;
  phonePort = toString cfg.phonePort;
  phoneMusicPath = "${private.cardRoot}/Music";
  sshKey = "/home/${config.services.deemix.user}/.ssh/id_rsa";

  musicSyncScript = pkgs.writeShellScript "music-sync" ''
    set -uo pipefail

    MUSIC_DIR="${musicDir}"
    QUEUE_FILE="${queueFile}"
    PHONE_USER=${lib.escapeShellArg phoneUser}
    PHONE_IP="${phoneIP}"
    PHONE_PORT="${phonePort}"
    PHONE_PATH="${phoneMusicPath}"
    SSH_KEY="${sshKey}"
    ORGANIZED_DIR="$MUSIC_DIR/Artists"
    NOTIFY_URL=${lib.escapeShellArg private.services.notifyUrl}
    MUSIC_ICON="/usr/share/icons/Papirus/48x48/apps/audio-x-generic.svg"

    mkdir -p "$(dirname "$QUEUE_FILE")"
    mkdir -p "$ORGANIZED_DIR"
    touch "$QUEUE_FILE"

    log() {
      echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >&2
    }

    notify_success() {
      local title="$1"
      local content="$2"
      # Escape special chars for JSON
      title=$(echo "$title" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n')
      content=$(echo "$content" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n')
      log "Sending notification: $title"
      ${pkgs.curl}/bin/curl -s -X POST "$NOTIFY_URL" \
        -H "Content-Type: application/json" \
        -d "{\"iconPath\": \"$MUSIC_ICON\", \"title\": \"$title\", \"type\": \"message\", \"content\": \"$content\", \"device\": \"nebuchadnezzar\", \"tags\": \"music,sync\", \"status\": \"default\", \"actions\": \"dismiss\"}" || log "Notification failed"
    }

    notify_fail() {
      local title="$1"
      local content="$2"
      # Escape special chars for JSON
      title=$(echo "$title" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n')
      content=$(echo "$content" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n')
      log "Sending notification: $title"
      ${pkgs.curl}/bin/curl -s -X POST "$NOTIFY_URL" \
        -H "Content-Type: application/json" \
        -d "{\"iconPath\": \"$MUSIC_ICON\", \"title\": \"$title\", \"type\": \"message\", \"content\": \"$content\", \"device\": \"nebuchadnezzar\", \"tags\": \"music,sync\", \"status\": \"emergency\", \"actions\": \"dismiss\"}" || log "Notification failed"
    }

    # Check if phone is reachable
    phone_available() {
      ${pkgs.iputils}/bin/ping -c 1 -W 2 "$PHONE_IP" >/dev/null 2>&1
    }

    # Organize a music file into Artists/Artist/Album structure
    organize_file() {
      local file="$1"
      [ -f "$file" ] || return 1

      local artist album
      artist=$(${pkgs.ffmpeg}/bin/ffprobe -v quiet -show_entries format_tags=artist -of csv=p=0 "$file" 2>/dev/null | head -1)
      album=$(${pkgs.ffmpeg}/bin/ffprobe -v quiet -show_entries format_tags=album -of csv=p=0 "$file" 2>/dev/null | head -1)

      [ -z "$artist" ] && { log "No artist tag for $file, skipping"; return 1; }
      [ -z "$album" ] && album="Singles"

      # Sanitize names
      artist=$(echo "$artist" | tr '/:;' '__,' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
      album=$(echo "$album" | tr '/:' '_' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

      local dest_dir="$ORGANIZED_DIR/$artist/$album"
      mkdir -p "$dest_dir"

      local filename=$(basename "$file")
      mv "$file" "$dest_dir/$filename"
      log "Organized: $filename -> $artist/$album"
      echo "$dest_dir/$filename"
    }

    # Sync file to phone
    sync_to_phone() {
      local file="$1"
      [ -f "$file" ] || return 1

      # Get relative path from Artists dir
      local rel_path="''${file#$ORGANIZED_DIR/}"
      local dest_dir=$(dirname "$rel_path")

      log "Syncing to phone: $rel_path"

      local rsync_err
      rsync_err=$(${pkgs.rsync}/bin/rsync -avz --mkpath --progress \
        -e "${pkgs.openssh}/bin/ssh -p $PHONE_PORT -i $SSH_KEY -o StrictHostKeyChecking=no -o ConnectTimeout=10" \
        "$file" \
        "$PHONE_USER@$PHONE_IP:$PHONE_PATH/Artists/$rel_path" 2>&1) && {
        log "Synced successfully: $rel_path"
        rm -f "$file"
        log "Removed local file: $file"
        # Clean up empty directories
        rmdir --parents --ignore-fail-on-non-empty "$(dirname "$file")" 2>/dev/null || true
        notify_success "Deemix: $(basename "$rel_path")" "Synced: .../Music/$rel_path"
        return 0
      } || {
        log "Failed to sync: $rel_path - $rsync_err"
        # Parse error for clean notification
        local err_msg="Unknown error"
        local track=$(basename "$rel_path")
        if echo "$rsync_err" | grep -q "Connection refused"; then
          notify_fail "Deemix: $track" "SSH offline - Start sshd in Termux | .../Music/$rel_path"
        elif echo "$rsync_err" | grep -q "No route to host\|Host is unreachable"; then
          notify_fail "Deemix: $track" "Phone offline - Device not on network | .../Music/$rel_path"
        elif echo "$rsync_err" | grep -q "Connection timed out"; then
          notify_fail "Deemix: $track" "Timeout - Phone not responding | .../Music/$rel_path"
        elif echo "$rsync_err" | grep -q "Permission denied"; then
          notify_fail "Deemix: $track" "Auth failed - Check SSH keys | .../Music/$rel_path"
        elif echo "$rsync_err" | grep -q "No space left"; then
          notify_fail "Deemix: $track" "Storage full - Free up space | .../Music/$rel_path"
        elif echo "$rsync_err" | grep -q "No such file or directory"; then
          notify_fail "Deemix: $track" "Path error - Directory issue | .../Music/$rel_path"
        else
          notify_fail "Deemix: $track" "Sync failed | .../Music/$rel_path"
        fi
        return 1
      }
    }

    # Add file to queue
    queue_add() {
      local file="$1"
      (
        ${pkgs.util-linux}/bin/flock -x 200
        if ! grep -qxF "$file" "$QUEUE_FILE" 2>/dev/null; then
          echo "$file" >> "$QUEUE_FILE"
          log "Queued: $file"
        fi
      ) 200>"$QUEUE_FILE.lock"
    }

    # Process queue
    process_queue() {
      [ -s "$QUEUE_FILE" ] || return 0

      if ! phone_available; then
        log "Phone not available, queue unchanged"
        return 1
      fi

      log "Processing queue..."
      local temp_queue=$(mktemp)
      local synced=0

      while IFS= read -r file; do
        [ -z "$file" ] && continue
        if [ -f "$file" ]; then
          if sync_to_phone "$file"; then
            synced=$((synced + 1))
          else
            echo "$file" >> "$temp_queue"
          fi
        fi
      done < "$QUEUE_FILE"

      mv "$temp_queue" "$QUEUE_FILE"
      log "Queue processed: $synced files synced"
    }

    # Process new file
    process_file() {
      local file="$1"
      log "Processing: $file"

      # Wait for file to be fully written
      sleep 2
      local size1=$(stat -c%s "$file" 2>/dev/null || echo 0)
      sleep 1
      local size2=$(stat -c%s "$file" 2>/dev/null || echo 0)

      while [ "$size1" != "$size2" ]; do
        sleep 1
        size1=$size2
        size2=$(stat -c%s "$file" 2>/dev/null || echo 0)
      done

      # Organize the file
      local organized_file
      organized_file=$(organize_file "$file") || return 1

      # Try to sync to phone
      if phone_available; then
        sync_to_phone "$organized_file" || queue_add "$organized_file"
      else
        local track=$(basename "$organized_file")
        local rel_path="''${organized_file#$ORGANIZED_DIR/}"
        log "Phone not available, queueing"
        queue_add "$organized_file"
        notify_fail "Deemix: $track" "Queued - Phone offline | .../Music/$rel_path"
      fi
    }

    # Clean up cover art and empty dirs from download dir
    cleanup_download_dir() {
      find "$MUSIC_DIR" -maxdepth 2 -type f \( -name "cover.jpg" -o -name "cover.png" -o -name "*.txt" \) -delete 2>/dev/null || true
      find "$MUSIC_DIR" -maxdepth 2 -type d -empty -delete 2>/dev/null || true
    }

    log "Music sync started"
    log "Watching: $MUSIC_DIR"
    log "Phone: $PHONE_USER@$PHONE_IP:$PHONE_PATH"

    # Process queue on startup
    process_queue

    # Watch for new files
    ${pkgs.inotify-tools}/bin/inotifywait -m -r \
      --exclude '(\.part|\.tmp|cover\.(jpg|png)|\.txt)$' \
      -e close_write -e moved_to \
      --format '%w%f' \
      "$MUSIC_DIR" 2>/dev/null | while read -r file; do

      # Skip if in Artists directory (already organized)
      [[ "$file" == "$ORGANIZED_DIR"* ]] && continue

      # Only process music files
      case "$file" in
        *.flac|*.mp3|*.m4a|*.opus|*.ogg|*.wav)
          process_file "$file"
          ;;
      esac

      # Periodic cleanup
      cleanup_download_dir
    done
  '';

  # Script to manually trigger queue processing
  processQueueScript = pkgs.writeShellScriptBin "music-sync-process-queue" ''
    QUEUE_FILE="${queueFile}"
    PHONE_USER=${lib.escapeShellArg phoneUser}
    PHONE_IP="${phoneIP}"
    PHONE_PORT="${phonePort}"
    PHONE_PATH="${phoneMusicPath}"
    SSH_KEY="${sshKey}"
    ORGANIZED_DIR="${musicDir}/Artists"

    if ! ${pkgs.iputils}/bin/ping -c 1 -W 2 "$PHONE_IP" >/dev/null 2>&1; then
      echo "Phone not available"
      exit 1
    fi

    [ -s "$QUEUE_FILE" ] || { echo "Queue empty"; exit 0; }

    echo "Processing queue..."
    temp_queue=$(mktemp)
    synced=0

    while IFS= read -r file; do
      [ -z "$file" ] && continue
      if [ -f "$file" ]; then
        rel_path="''${file#$ORGANIZED_DIR/}"
        if ${pkgs.rsync}/bin/rsync -avz --mkpath --progress \
          -e "${pkgs.openssh}/bin/ssh -p $PHONE_PORT -i $SSH_KEY -o StrictHostKeyChecking=no -o ConnectTimeout=10" \
          "$file" \
          "$PHONE_USER@$PHONE_IP:$PHONE_PATH/Artists/$rel_path"; then
          echo "Synced: $rel_path"
          rm -f "$file"
          rmdir --parents --ignore-fail-on-non-empty "$(dirname "$file")" 2>/dev/null || true
          synced=$((synced + 1))
        else
          echo "$file" >> "$temp_queue"
        fi
      fi
    done < "$QUEUE_FILE"

    mv "$temp_queue" "$QUEUE_FILE"
    echo "Done: $synced files synced"
  '';

  # Script to show queue status
  queueStatusScript = pkgs.writeShellScriptBin "music-sync-status" ''
    QUEUE_FILE="${queueFile}"
    echo "=== Music Sync Status ==="
    echo "Queue file: $QUEUE_FILE"
    if [ -s "$QUEUE_FILE" ]; then
      echo "Queued files:"
      cat "$QUEUE_FILE"
      echo ""
      echo "Total: $(wc -l < "$QUEUE_FILE") files"
    else
      echo "Queue is empty"
    fi

    echo ""
    echo "Phone reachable: $(${pkgs.iputils}/bin/ping -c 1 -W 2 ${phoneIP} >/dev/null 2>&1 && echo "yes" || echo "no")"
  '';

in
{
  options.services.deemix.musicSync = {
    phoneAddress = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.2";
      description = "The phone's address, which new songs are copied to over SSH. Set it in the host file (from the vault).";
    };

    phonePort = lib.mkOption {
      type = lib.types.port;
      example = 8022;
      description = "The port the phone's SSH server (Termux) listens on. Set it in the host file (from the vault).";
    };
  };

  config = {
    # Create directories with correct ownership
    systemd.tmpfiles.rules = [
      "d ${musicDir}/Artists 0755 ${config.services.deemix.user} users -"
      "d /home/${config.services.deemix.user}/.local/share/music-sync 0755 ${config.services.deemix.user} users -"
    ];

    # Music sync service
    systemd.services.matrix-server-deemix-music-sync = {
      description = "Music sync to phone";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" "docker-matrix-server-deemix.service" ];
      wants = [ "network-online.target" ];

      serviceConfig = {
        Type = "simple";
        User = config.services.deemix.user;
        Group = "users";
        ExecStart = musicSyncScript;
        Restart = "always";
        RestartSec = 10;
      };
    };

    # Timer to periodically process queue (every 5 minutes)
    systemd.services.matrix-server-deemix-music-sync-queue = {
      description = "Process music sync queue";
      serviceConfig = {
        Type = "oneshot";
        User = config.services.deemix.user;
        ExecStart = "${processQueueScript}/bin/music-sync-process-queue";
      };
    };

    systemd.timers.matrix-server-deemix-music-sync-queue = {
      description = "Periodically process music sync queue";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "5min";
      };
    };

    # Add helper scripts to system packages
    environment.systemPackages = [
      processQueueScript
      queueStatusScript
    ];
  };
}
