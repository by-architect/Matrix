# container-status-jq — how a container's log line went, read from the line.
#
# Docker files everything a container writes to stderr as an error, and many
# programs write all their logs there. A line that names its own level is
# judged by that level. One that names none (a crash trace, say) gives null,
# so it keeps the journal's priority and no error is hidden.
#
# A jq definition, shared by printer-helper-lib.nix and log-script.nix. It
# takes a journal record or one matrix-logger already saved. No single quotes
# in it: it sits inside a single-quoted jq program.
''
  def container_status:
    if .CONTAINER_NAME != null or .CONTAINER_ID != null
       or (.service == "systemd" and .command == "docker") then
      ((.MESSAGE // .log // "")
        # journalctl writes a line with color codes as a list of bytes.
        | if type == "array" then implode else tostring end
        | gsub("\u001b\\[[0-9;]*m"; "")) as $text
      | (first(
          # 2026-01-31T10:00:00Z INFO …, [WARN] …, OCSF NET:OPEN [MED] …
          ($text | capture("^\\s*(?:\\[?[0-9]{4}[-/][0-9]{2}[-/][0-9]{2}[T ][0-9:.,]+ ?(?:Z|[+-][0-9:]+)?\\]?\\s+)?(?:OCSF [A-Z_]+(?::[A-Z_]+)?\\s+)?\\[?(?<level>[A-Z]+)\\]?(?=[\\s:]|$)")),
          # level=info msg=…
          ($text | capture("(?:^|\\s)level=\"?(?<level>[A-Za-z]+)")),
          # {"level":"info",…}
          ($text | capture("^\\s*\\{.*?\"(?:level|severity)\"\\s*:\\s*\"(?<level>[A-Za-z]+)\""))
        ) // {level: ""}).level
      | ascii_downcase
      | if IN("trace", "debug", "info", "notice") then "success"
        elif IN("warn", "warning", "low", "med") then "warn"
        else null end
    else null end;
''
