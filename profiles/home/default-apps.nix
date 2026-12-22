# default-apps — which program opens which kind of file.
#
# How it works:
#   1. Sets ghostty as the terminal.
#   2. Videos open in VLC, images in Loupe, mail and calendars in
#      Thunderbird, folders in Nautilus.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/default-apps.nix ];
#              (the media-base profile imports it too)
{ ... }:
{
  config = {
    home.sessionVariables = {
      TERMINAL = "ghostty";
    };

    xdg.mimeApps = {
      enable = true;
      defaultApplications = {
        # Video -> VLC
        "video/mp4" = "vlc.desktop";
        "video/x-matroska" = "vlc.desktop";
        "video/webm" = "vlc.desktop";
        "video/quicktime" = "vlc.desktop";
        "video/mpeg" = "vlc.desktop";
        "video/x-msvideo" = "vlc.desktop";
        "video/x-ms-wmv" = "vlc.desktop";
        "video/x-flv" = "vlc.desktop";
        "video/3gpp" = "vlc.desktop";
        "video/ogg" = "vlc.desktop";

        # Images -> Loupe (GNOME picture viewer)
        "image/png" = "org.gnome.Loupe.desktop";
        "image/jpeg" = "org.gnome.Loupe.desktop";
        "image/gif" = "org.gnome.Loupe.desktop";
        "image/bmp" = "org.gnome.Loupe.desktop";
        "image/webp" = "org.gnome.Loupe.desktop";
        "image/tiff" = "org.gnome.Loupe.desktop";
        "image/svg+xml" = "org.gnome.Loupe.desktop";
        "image/avif" = "org.gnome.Loupe.desktop";
        "image/heic" = "org.gnome.Loupe.desktop";

        # Mail -> Thunderbird
        "message/rfc822" = "thunderbird.desktop";
        "x-scheme-handler/mailto" = "thunderbird.desktop";
        "text/calendar" = "thunderbird.desktop";
        "text/x-vcard" = "thunderbird.desktop";

        # File manager -> Nautilus (GNOME Files)
        "inode/directory" = "org.gnome.Nautilus.desktop";
      };
    };
  };
}
