# cli-base — everyday terminal tools, wanted on every machine.
# Archives, video and downloads, disks and USB, and two AI assistants.
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/cli-base.nix ];
{ config, pkgs, pkgs-unstable, lib, ... }:
{
  imports = [ ../../modules/home-manager/apps/vim ];

  config = {
    home.packages = with pkgs; [
      rar
      appimage-run
      usbutils
      ffmpeg
      wf-recorder
      p7zip
      yt-dlp
      pkgs-unstable.claude-code
      # Claude Code can also load proxy credentials from settings.json.
      # Override those settings for this invocation only.
      (pkgs.writeShellScriptBin "claude-direct" ''
        unset CLIPROXYAPI_API_KEY ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY
        exec ${lib.getExe pkgs-unstable.claude-code} --settings ${lib.escapeShellArg (builtins.toJSON {
          forceLoginMethod = "claudeai";
          apiKeyHelper = "";
          env = {
            ANTHROPIC_BASE_URL = "";
            ANTHROPIC_AUTH_TOKEN = "";
            ANTHROPIC_API_KEY = "";
          };
        })} "$@"
      '')
      speedtest-cli
      gdu
      inotify-tools
      rsync
      ntfs3g
      # Here and not in media-base: the server wants vlc without the chat apps.
      vlc
      # Writes an installer image to a USB stick; belongs with usbutils.
      bootiso
      pkgs-unstable.antigravity-cli
    ];
  };
}
