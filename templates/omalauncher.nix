# Files relative to Omalauncher's configuration directory. This example
# stays in Nixup until we choose the layout and confirm the app's directory.
{
  "widgets/logos.owl" = ''
    face "logos" {
      meta { owl: 10 }

      source now = clock every 1m

      Text {
        text: fmtTime(now, "HH:mm")
        style: huge
      }
    }
  '';
}
