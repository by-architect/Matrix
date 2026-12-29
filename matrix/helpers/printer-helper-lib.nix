# printer-helper-lib — the shared bash library inside every mkApp tool.
#
# printer-helper.nix pastes this text into each tool, above its own script.
# It gives colors, --help screens, box tables, small helpers and log_output.
{ ... }:

''
  # ============================================================================
  # PRINTER HELPER — shared output library
  # ============================================================================
  #
  # Concatenated into every tool built with printer-helper.nix's mkApp, above
  # the tool's own script. Never sourced, so shellcheck sees this and the caller
  # as one program. See printer-helper.nix for why.
  #
  # Two things every tool in this repo prints:
  #
  #   help_output   the --help screen, rendered from the MATRIX_HELP_SPEC that
  #                 mkApp generates out of Nix data
  #   table_*       the ╭─ … ╮ box-drawing table
  #
  # Colors arrive from the theme as C_ACCENT / C_SUCCESS / C_ERROR / C_WARNING /
  # C_MUTED / C_INFO / C_HEADING plus C_RESET / C_BOLD / C_DIM. Nothing below
  # hardcodes an escape sequence, and no tool should declare its own.
  # ============================================================================

  # --- color gating -----------------------------------------------------------
  # Colors are for humans. When stdout is a pipe or a file — a script parsing
  # `matrix services`, the smoke tests capturing output, a redirect into a log —
  # escape sequences are noise that breaks string comparisons, so drop them.
  # NO_COLOR is the cross-tool convention; MATRIX_COLOR=always forces them back
  # on for when you really are piping into something that renders them.
  printer_use_color() {
    case "''${MATRIX_COLOR:-auto}" in
      always) return 0 ;;
      never) return 1 ;;
    esac
    [ -z "''${NO_COLOR:-}" ] && [ -t 1 ]
  }

  # A palette without a heading role (an older theme file) still draws
  # headings: bold alone, as they always were.
  C_HEADING="''${C_HEADING:-}"

  if ! printer_use_color; then
    C_RESET="" C_BOLD="" C_DIM=""
    C_ACCENT="" C_SUCCESS="" C_ERROR="" C_WARNING="" C_MUTED="" C_INFO="" C_HEADING=""
  fi

  # The gate above runs once, when the library is loaded. That is right for a
  # tool whose stdout does not change, and wrong for anything that writes a log
  # line into a pipe: `fct-cp` is started from a terminal, so colors are on by
  # the time `fct_log` pipes through systemd-cat, and the escapes end up stored
  # in the journal.
  #
  # Callers that emit into a pipe therefore re-decide at call time. `local` in
  # the caller shadows the globals for everything it calls, including color_for,
  # so blanking them here is enough.
  printer_colors_off_unless_tty() {
    printer_use_color && return 0
    C_RESET="" C_BOLD="" C_DIM=""
    C_ACCENT="" C_SUCCESS="" C_ERROR="" C_WARNING="" C_MUTED="" C_INFO="" C_HEADING=""
  }

  # --- primitives -------------------------------------------------------------

  # Length of a string as it appears on screen, ignoring SGR escapes.
  #
  # The reason this exists: every table in this repo used to measure cells with
  # ''${#s}, which counts the escape bytes too. That worked only because no cell
  # was ever colored — the color was printed around the padding instead. Cells
  # carry their own color now, so measuring has to skip the escapes or every
  # column drifts by about nine characters per color.
  #
  # Pure bash rather than sed, because it runs once per cell.
  visible_width() {
    local s="$1" out=""
    while [ "$s" != "''${s#*$'\033['}" ]; do
      out+="''${s%%$'\033['*}"
      s="''${s#*$'\033['}"
      s="''${s#*m}"
    done
    out+="$s"
    printf '%s' "''${#out}"
  }

  _repeat() {
    local ch="$1" n="$2" out="" i
    for ((i = 0; i < n; i++)); do out+="$ch"; done
    printf '%s' "$out"
  }

  # The escape sequence for a semantic role, or "" when color is off.
  color_for() {
    case "$1" in
      accent) printf '%s' "$C_ACCENT" ;;
      success) printf '%s' "$C_SUCCESS" ;;
      error) printf '%s' "$C_ERROR" ;;
      warning) printf '%s' "$C_WARNING" ;;
      muted) printf '%s' "$C_MUTED" ;;
      info) printf '%s' "$C_INFO" ;;
      heading) printf '%s' "$C_HEADING" ;;
      bold) printf '%s' "$C_BOLD" ;;
      dim) printf '%s' "$C_DIM" ;;
      *) printf ''' ;;
    esac
  }

  # Wrap text in a themed color: cell success "● active"
  cell() {
    printf '%s%s%s' "$(color_for "$1")" "$2" "$C_RESET"
  }

  # One-line messages, so tools stop hand-rolling dim/red printfs.
  note() { printf '%s%s%s\n' "$C_DIM" "$1" "$C_RESET"; }
  warn() { printf '%s%s%s\n' "$C_WARNING" "$1" "$C_RESET" >&2; }
  fail() { printf '%s%s%s\n' "$C_ERROR" "$1" "$C_RESET" >&2; }

  # --- asking -----------------------------------------------------------------
  #
  # For commands that would otherwise need a name the person has to look up
  # first — which backup, which device. Questions and menus go to stderr.
  # Read from the terminal already attached to stdin when available. Some
  # project shells cannot open /dev/tty. A pipe must never answer a prompt.

  prompt_with_input() {
    if [ -t 0 ]; then "$@"; else "$@" < /dev/tty; fi
  }

  prompt_has_tty() { prompt_with_input : 2>/dev/null; }

  # prompt_line "Question" [default]  -> the answer, or the default when empty
  prompt_line() {
    local question="$1" default="''${2:-}" reply=""
    prompt_has_tty || { fail "no terminal to ask on: $question"; return 1; }
    if [ -n "$default" ]; then
      printf '%s?%s %s %s[%s]%s: ' "$C_ACCENT" "$C_RESET" "$question" "$C_DIM" "$default" "$C_RESET" >&2
    else
      printf '%s?%s %s: ' "$C_ACCENT" "$C_RESET" "$question" >&2
    fi
    IFS= prompt_with_input read -r reply || return 1
    printf '%s\n' "''${reply:-$default}"
  }

  # prompt_yes_no "Question" [y|n]  -> success for yes. The default is what
  # an empty answer means; it is shown in capitals, as usual.
  prompt_yes_no() {
    local question="$1" default="''${2:-n}" hint reply=""
    prompt_has_tty || { fail "no terminal to ask on: $question"; return 1; }
    if [ "$default" = y ]; then hint="Y/n"; else hint="y/N"; fi
    printf '%s?%s %s %s[%s]%s: ' "$C_ACCENT" "$C_RESET" "$question" "$C_DIM" "$hint" "$C_RESET" >&2
    IFS= prompt_with_input read -r reply || return 1
    reply="''${reply:-$default}"
    case "$reply" in y* | Y*) return 0 ;; *) return 1 ;; esac
  }

  # prompt_choice "Question" line1 line2 ...  -> the number of the chosen line
  #
  # A numbered menu. The number rather than the line comes back, because a
  # line is for reading (it may carry columns and color) and the caller
  # wants the thing behind it. q cancels, as a failure.
  prompt_choice() {
    local question="$1"; shift
    local count=$# i=1 line reply
    [ "$count" -gt 0 ] || { fail "nothing to choose from"; return 1; }
    prompt_has_tty || { fail "no terminal to ask on: $question"; return 1; }
    for line in "$@"; do
      printf '  %s%*d%s  %s\n' "$C_ACCENT" "''${#count}" "$i" "$C_RESET" "$line" >&2
      i=$((i + 1))
    done
    while true; do
      printf '%s?%s %s %s[1-%d, q to cancel]%s: ' "$C_ACCENT" "$C_RESET" "$question" "$C_DIM" "$count" "$C_RESET" >&2
      IFS= prompt_with_input read -r reply || return 1
      case "$reply" in
        q | Q) return 1 ;;
        "" | *[!0-9]*) : ;;
        *)
          if [ "$reply" -ge 1 ] && [ "$reply" -le "$count" ]; then
            printf '%s\n' "$reply"
            return 0
          fi
          ;;
      esac
      printf '%stype a number from 1 to %d%s\n' "$C_WARNING" "$count" "$C_RESET" >&2
    done
  }

  # --- state files ------------------------------------------------------------
  #
  # Every tool here keeps state or config somewhere, and a tool that assumes
  # its directory already exists fails on exactly one machine: a fresh one.
  # These make "create it if it is not there" one call instead of four lines
  # copied into each service, and — the part that matters — they *repair*
  # rather than only create.
  #
  # `[ -f "$f" ]` is not the right guard, and that is not hypothetical: a
  # zero-byte state file passes it, and jq reading a zero-byte file exits 0
  # with no output, so a read-modify-write cycle happily writes the empty file
  # back. The state stays empty forever and nothing ever reports an error.
  # Validity, not existence, is the condition worth checking.

  # Create a directory and everything above it. Mode applies to the directory
  # itself; owner is best-effort, since only root can give a file away.
  ensure_dir() {
    local dir="$1" mode="''${2:-}" owner="''${3:-}"
    [ -n "$dir" ] || return 0
    if [ ! -d "$dir" ]; then
      mkdir -p "$dir" || { fail "could not create $dir"; return 1; }
    fi
    [ -n "$mode" ] && chmod "$mode" "$dir" 2>/dev/null
    [ -n "$owner" ] && chown "$owner" "$dir" 2>/dev/null
    return 0
  }

  # Create a JSON file holding `seed` if it is missing, empty, or not parseable
  # — and its parent directory with it. Returns non-zero only if the file
  # cannot be written at all.
  ensure_json() {
    local file="$1" seed="''${2:-}" mode="''${3:-0664}" owner="''${4:-}"
    [ -n "$file" ] || return 0
    # An empty object by default: every state file here is a map.
    [ -n "$seed" ] || seed='{}'

    ensure_dir "$(dirname "$file")" 0775 "$owner" || return 1

    if [ -s "$file" ] && jq -e . "$file" >/dev/null 2>&1; then
      return 0
    fi

    # Say so when replacing something that was there: silently overwriting a
    # corrupt file is how you lose the one clue about what corrupted it.
    if [ -e "$file" ]; then
      warn "$file was not valid JSON; resetting it to $seed"
    fi

    printf '%s\n' "$seed" > "$file" || { fail "could not write $file"; return 1; }
    chmod "$mode" "$file" 2>/dev/null
    [ -n "$owner" ] && chown "$owner" "$file" 2>/dev/null
    return 0
  }

  # A 20-cell progress bar for a whole-number percentage.
  progress_bar() {
    local pct="$1" width=20 filled i out=""
    # Anything non-numeric (or empty) reads as 0 rather than crashing the
    # table; a state file is written by another process and can be caught
    # mid-update.
    if [ -z "$pct" ] || [ -n "''${pct//[0-9]/}" ]; then pct=0; fi
    [ "$pct" -gt 100 ] && pct=100
    filled=$((pct * width / 100))
    for ((i = 0; i < width; i++)); do
      if [ "$i" -lt "$filled" ]; then out="$out█"; else out="$out░"; fi
    done
    printf '%s' "$out"
  }

  # A byte count as something a person can read: 1536 -> "1.5 KB".
  #
  # Integer arithmetic only — this runs inside log lines on hosts where a
  # floating-point awk is not worth depending on, and one decimal place is all
  # the precision a transfer summary needs.
  human_bytes() {
    local b="$1" unit whole frac
    if [ -z "$b" ] || [ -n "''${b//[0-9]/}" ]; then printf '0 B'; return 0; fi

    local -a units=(B KB MB GB TB PB)
    local i=0
    while [ "$b" -ge 1024 ] && [ "$i" -lt 5 ]; do
      # Keep one decimal digit by scaling before the final divide.
      frac=$(( (b % 1024) * 10 / 1024 ))
      b=$(( b / 1024 ))
      i=$(( i + 1 ))
    done
    unit="''${units[$i]}"
    whole="$b"
    if [ "$i" -eq 0 ]; then
      printf '%s %s' "$whole" "$unit"
    else
      printf '%s.%s %s' "$whole" "''${frac:-0}" "$unit"
    fi
  }

  # A timestamp as something a person can read at a glance.
  #
  # Within the last month that means "how long ago" — an event from 3 minutes
  # back is far easier to judge than a full ISO string, and the exact second is
  # rarely what you wanted. Past a month the elapsed count stops meaning
  # anything ("9w ago" — but which day?), so it becomes a date instead.
  #
  # Accepts anything `date -d` understands; an unparseable value passes through
  # untouched rather than being reported as some wrong time.
  relative_time() {
    # `at`, not `then` — `then` is a shell keyword, and using it as a variable
    # name here parses but reads as a broken if-statement to both shellcheck
    # and anyone maintaining this.
    local when="$1" at now delta
    [ -n "$when" ] || { printf '''; return 0; }

    at="$(date -d "$when" +%s 2>/dev/null)" || { printf '%s' "$when"; return 0; }
    [ -n "$at" ] || { printf '%s' "$when"; return 0; }
    now="$(date +%s)"
    delta=$(( now - at ))

    # Clock skew across hosts, or an event stamped a moment in the future.
    if [ "$delta" -lt 0 ]; then
      printf 'just now'
    elif [ "$delta" -lt 60 ]; then
      printf 'just now'
    elif [ "$delta" -lt 3600 ]; then
      printf '%dm ago' $(( delta / 60 ))
    elif [ "$delta" -lt 86400 ]; then
      printf '%dh ago' $(( delta / 3600 ))
    elif [ "$delta" -lt 604800 ]; then
      printf '%dd ago' $(( delta / 86400 ))
    elif [ "$delta" -lt 2592000 ]; then
      printf '%dw ago' $(( delta / 604800 ))
    elif [ "$(date -d "$when" +%Y)" = "$(date +%Y)" ]; then
      # Past a month the elapsed count stops meaning anything — "6w ago" tells
      # you less than a date does. Same year, so the year adds nothing and the
      # width is better spent on the time.
      date -d "$when" '+%d %b %H:%M' 2>/dev/null || printf '%s' "$when"
    else
      date -d "$when" '+%d %b %Y' 2>/dev/null || printf '%s' "$when"
    fi
  }

  # Keep the tail of an over-long value, marking the cut with a leading ellipsis.
  # Paths are far more identifiable by their end than their beginning.
  truncate_tail() {
    local value="$1" max="$2"
    if [ "''${#value}" -gt "$max" ]; then
      printf '%s' "…''${value: -$((max - 1))}"
    else
      printf '%s' "$value"
    fi
  }

  # --- tables -----------------------------------------------------------------
  #
  #   table_begin "nebuchadnezzar"
  #   table_align l l r                    # optional, default all-left
  #   table_columns NAME STATUS            # optional bold header row
  #   table_row "matrix-rsync" "$(cell success "● active")"
  #   table_empty "unreachable or no matrix services"
  #   table_end
  #
  # Rows are buffered so widths can be measured once and the frame drawn to fit.
  # Any number of columns; cells may carry color.

  # Cells are joined on US (0x1f) rather than TAB. Tab is an IFS *whitespace*
  # character, so bash collapses runs of it and silently drops empty fields —
  # which would lose the blank rate/eta columns in `matrix status`.
  _TBL_SEP=$'\x1f'
  _TBL_TITLE=""
  _TBL_EMPTY=""
  _TBL_EMPTY_ROLE="error"
  _TBL_NCOLS=0
  declare -a _TBL_HEADER=()
  declare -a _TBL_ALIGN=()
  declare -a _TBL_ROWS=()
  declare -a _TBL_WIDTHS=()
  declare -a _TBL_CELLS=()

  table_begin() {
    _TBL_TITLE="$1"
    _TBL_EMPTY=""
    _TBL_EMPTY_ROLE="error"
    _TBL_NCOLS=0
    _TBL_HEADER=()
    _TBL_ALIGN=()
    _TBL_ROWS=()
    _TBL_WIDTHS=()
  }

  table_align() { _TBL_ALIGN=("$@"); }
  table_columns() { _TBL_HEADER=("$@"); }

  # The line shown instead of a frame when there are no rows, and the role to
  # colour it with.
  #
  # The role defaults to error because that is what an empty table used to mean
  # everywhere — an unreachable host, a service that returned nothing. It is
  # not always what it means: "nothing to tidy" and "nothing wrong with 3402
  # songs" are the good outcome, and printing those in red reads as a failure
  # every time you run the check. Callers with good news pass `success`.
  table_empty() { _TBL_EMPTY="$1"; _TBL_EMPTY_ROLE="''${2:-error}"; }

  _tbl_join() {
    local out="" first=1 c
    for c in "$@"; do
      if [ "$first" -eq 1 ]; then out="$c"; first=0; else out+="$_TBL_SEP$c"; fi
    done
    printf '%s' "$out"
  }

  table_row() { _TBL_ROWS+=("$(_tbl_join "$@")"); }

  _tbl_split() { IFS="$_TBL_SEP" read -r -a _TBL_CELLS <<< "$1"; }

  _tbl_pad() {
    local text="$1" width="$2" align="$3" w pad
    w="$(visible_width "$text")"
    pad=$((width - w))
    [ "$pad" -lt 0 ] && pad=0
    if [ "$align" = "r" ]; then
      printf '%s%s' "$(_repeat " " "$pad")" "$text"
    else
      printf '%s%s' "$text" "$(_repeat " " "$pad")"
    fi
  }

  _tbl_measure() {
    local i w
    _tbl_split "$1"
    for i in "''${!_TBL_CELLS[@]}"; do
      w="$(visible_width "''${_TBL_CELLS[$i]}")"
      if [ "$i" -ge "$_TBL_NCOLS" ]; then
        _TBL_NCOLS=$((i + 1))
        _TBL_WIDTHS[i]=0
      fi
      [ "$w" -gt "''${_TBL_WIDTHS[$i]:-0}" ] && _TBL_WIDTHS[i]="$w"
    done
    return 0
  }

  _tbl_line() {
    local bold="$2" out="" i align text
    _tbl_split "$1"
    for ((i = 0; i < _TBL_NCOLS; i++)); do
      [ "$i" -gt 0 ] && out+="  "
      align="''${_TBL_ALIGN[$i]:-l}"
      text="''${_TBL_CELLS[$i]:-}"
      [ "$bold" = "1" ] && text="$C_BOLD$text$C_RESET"
      out+="$(_tbl_pad "$text" "''${_TBL_WIDTHS[$i]}" "$align")"
    done
    # The frame is drawn in grey. It used to be the accent color, and a
    # bright line down both sides of every row competed with the cells it
    # was there to hold; the title keeps the accent.
    printf '%s│%s %s %s│%s\n' "$C_DIM" "$C_RESET" "$out" "$C_DIM" "$C_RESET"
  }

  table_end() {
    # Degenerate frame for the nothing-to-show case, matching what these tables
    # printed before: ╭─ host ─ message
    if [ "''${#_TBL_ROWS[@]}" -eq 0 ]; then
      if [ -n "$_TBL_EMPTY" ]; then
        printf '%s╭─ %s%s%s%s ─ %s%s%s\n' \
          "$C_DIM" "$C_RESET" "$C_BOLD$C_ACCENT$_TBL_TITLE" "$C_RESET" "$C_DIM" \
          "$(color_for "$_TBL_EMPTY_ROLE")" "$_TBL_EMPTY" "$C_RESET"
      fi
      return 0
    fi

    local row idx inner label dashes

    [ "''${#_TBL_HEADER[@]}" -gt 0 ] && _tbl_measure "$(_tbl_join "''${_TBL_HEADER[@]}")"
    for row in "''${_TBL_ROWS[@]}"; do
      _tbl_measure "$row"
    done

    # Layout is "│ c1  c2  c3 │": one space inside each bar, two between columns.
    inner=0
    for idx in "''${!_TBL_WIDTHS[@]}"; do inner=$((inner + _TBL_WIDTHS[idx])); done
    inner=$((inner + 2 * (_TBL_NCOLS - 1)))

    # Top rule: ╭─ title ──────╮ — dashes make up whatever the title does not.
    # The rule is grey like the sides; only the title carries the accent.
    label=" $_TBL_TITLE "
    dashes=$((inner + 1 - ''${#label}))
    [ "$dashes" -lt 0 ] && dashes=0
    printf '%s╭─%s%s%s%s%s╮%s\n' \
      "$C_DIM" "$C_RESET$C_BOLD$C_ACCENT" "$label" "$C_RESET$C_DIM" \
      "$(_repeat "─" "$dashes")" "$C_DIM" "$C_RESET"

    [ "''${#_TBL_HEADER[@]}" -gt 0 ] && _tbl_line "$(_tbl_join "''${_TBL_HEADER[@]}")" 1
    for row in "''${_TBL_ROWS[@]}"; do
      _tbl_line "$row" 0
    done

    printf '%s╰%s╯%s\n' "$C_DIM" "$(_repeat "─" $((inner + 2)))" "$C_RESET"
  }

  # --- help -------------------------------------------------------------------
  #
  # MATRIX_HELP_SPEC is generated by mkApp from the Nix `help` attribute, so the
  # help text and the thing it documents are declared in one place and shipped
  # together. --json falls out for free.
  #
  # Every command answers -h at every depth: `matrix security network -h` and
  # `matrix -h` are the same question asked of two nodes of one declaration,
  # answered by the same code — rather than a second screen written by hand,
  # which is the copy that goes stale.
  #
  # A word is looked up as a declared topic first. A word with no topic of its
  # own still gets a screen, built from the lines of its parent that begin
  # with it: `fct trash -h` shows `trash`, `trash restore <n>` and `trash
  # empty`, with the parent's options. So only a command with more to say than
  # one line needs a topic, and no command is ever left without an answer.
  #
  # The rule every tool follows with this:
  #
  #   - `<command> ... -h` shows the screen of the deepest word it can find,
  #     so arguments after the command (a MAC, a file) do not get in the way:
  #       if help_wanted "$@"; then help_output "$@"; exit 0; fi
  #   - a command that only groups others (`matrix health`, `matrix sync`)
  #     shows its screen when given nothing, instead of guessing which of them
  #     was meant; running all of them is a command of its own (check-all).

  # Sections whose lines are not commands, so a word is never looked up there.
  _HELP_NOT_COMMANDS='^(Options|Notes|Environment|Paths|Logs|Examples|More help)$'

  # Did the caller ask for help anywhere in these arguments? Stops at "--":
  # every word after it belongs to a command being run, not to this tool.
  help_wanted() {
    local arg
    for arg in "$@"; do
      case "$arg" in
        --) return 1 ;;
        -h | --help) return 0 ;;
      esac
    done
    return 1
  }

  # Walk the spec along a path of words. Prints "<words used><TAB><node>".
  #
  # Stops at the first word that leads nowhere, rather than failing: in
  # `matrix security network rename aa:bb -h` the MAC address is an argument,
  # and the screen wanted is `network rename`'s.
  _help_resolve() {
    jq -r --arg skip "$_HELP_NOT_COMMANDS" '
      def lines_for($node; $w):
        [ $node.sections[]?
          | select(.section | test($skip) | not)
          | .items[]
          | select([.action | split(" / ")[] | split(" ")[0]] | index($w)) ];
      reduce $ARGS.positional[] as $w (
        { node: ., used: 0, done: false };
        if .done then .
        else
          ([.node.topics[]? | select(.name == $w)] | first) as $topic
          | if $topic != null then .node = $topic | .used += 1
            else
              lines_for(.node; $w) as $lines
              | if ($lines | length) > 0 then
                  .node = {
                    name: $w,
                    description: (if ($lines | length) == 1 then $lines[0].desc else "" end),
                    usage: "",
                    lines: $lines,
                    sections: [ .node.sections[]? | select(.section == "Options") ],
                    paths: [],
                    topics: []
                  }
                  | .used += 1
                  | .done = true
                else .done = true end
            end
        end)
      | "\(.used)\t\(.node | tojson)"
    ' --args "$@" <<< "$MATRIX_HELP_SPEC"
  }

  # The widest the first column of a help screen gets, and one line of it.
  _HELP_MAX_WIDTH=30
  _help_line() {
    local action="$1" desc="$2" width="$3"
    if [ "''${#action}" -gt "$width" ]; then
      printf '  %s%s%s\n  %s  %s\n' "$C_ACCENT" "$action" "$C_RESET" "$(_tbl_pad "" "$width" l)" "$desc"
    else
      printf '  %s%s%s  %s\n' "$C_ACCENT" "$(_tbl_pad "$action" "$width" l)" "$C_RESET" "$desc"
    fi
  }

  # Render one node of the help spec. `prefix` is the command line above it
  # ("matrix security "), so the title reads as what you would type.
  _help_render() {
    local node="$1" prefix="$2"
    local name description usage width kind action desc path

    # A node made from its parent's lines has no usage of its own: the lines
    # are the usage, written out in full. Several lines also get a section,
    # so each one keeps its explanation.
    if [ "$(jq -r 'has("lines")' <<< "$node")" = true ]; then
      node="$(jq -c --arg p "$prefix" '
        .usage = ([.lines[].action | $p + .] | join("\n       "))
        | .sections = ((if (.lines | length) > 1
                        then [{ section: "Commands", items: .lines }]
                        else [] end) + .sections)
      ' <<< "$node")"
    fi

    name="$(jq -r '.name' <<< "$node")"
    description="$(jq -r '.description // empty' <<< "$node")"
    usage="$(jq -r '.usage // empty' <<< "$node")"

    printf '%s%s%s' "$C_BOLD$C_ACCENT" "$prefix$name" "$C_RESET"
    [ -n "$description" ] && printf ' — %s' "$description"
    printf '\n\n'

    # Deliberately unstyled, so the literal "Usage: <name>" the smoke tests
    # assert on survives regardless of whether colour is on.
    [ -n "$usage" ] && printf 'Usage: %s\n' "$usage"

    # One column width across sections and paths, so the whole screen lines
    # up rather than each block finding its own alignment — up to a limit.
    # One long line (a command with all its arguments) would otherwise push
    # every explanation on the screen far to the right; a line longer than
    # the limit gets a line of its own, with its explanation below it.
    width="$(jq -r '
      [ (.sections[]?.items[]?.action), (.paths[]?.name) ]
      | map(length) | max // 0
    ' <<< "$node")"
    [ "$width" -gt "$_HELP_MAX_WIDTH" ] && width="$_HELP_MAX_WIDTH"

    while IFS=$'\t' read -r kind action desc; do
      case "$kind" in
        S) printf '\n%s%s%s\n' "$C_BOLD$C_HEADING" "$action" "$C_RESET" ;;
        I) _help_line "$action" "$desc" "$width" ;;
        *) : ;;
      esac
    done < <(jq -r '.sections[]? | ("S\t" + .section + "\t"), (.items[] | "I\t" + .action + "\t" + .desc)' <<< "$node")

    # Topics get their own section, so a screen says what else can be asked of
    # it rather than leaving `matrix log` to be discovered by guessing.
    # Their names are written out as whole commands, so they get a column
    # width of their own rather than stretching every section above.
    if [ "$(jq -r '[.topics[]?] | length' <<< "$node")" != "0" ]; then
      local topic_width
      topic_width="$(jq -r --arg p "$prefix$name " '[.topics[]? | ($p + .name) | length] | max // 0' <<< "$node")"
      printf '\n%sMore help%s\n' "$C_BOLD$C_HEADING" "$C_RESET"
      while IFS=$'\t' read -r action desc; do
        printf '  %s%s%s  %s\n' "$C_ACCENT" "$(_tbl_pad "$action" "$topic_width" l)" "$C_RESET" "$desc"
      done < <(jq -r --arg p "$prefix$name " \
        '.topics[]? | [($p + .name), (.description // "")] | @tsv' <<< "$node")
    fi

    # Where this tool reads and writes. Worth its own section rather than prose
    # in a description: "where does the logger actually put things" is a
    # question people ask of a running system, and the answer should come from
    # the tool rather than from documentation, which can drift.
    if [ "$(jq -r '[.paths[]?] | length' <<< "$node")" != "0" ]; then
      printf '\n%sPaths%s\n' "$C_BOLD$C_HEADING" "$C_RESET"
      while IFS=$'\t' read -r name path desc; do
        _help_line "$name" "$path" "$width"
        [ -n "$desc" ] && printf '  %s  %s%s%s\n' "$(_tbl_pad "" "$width" l)" "$C_DIM" "$desc" "$C_RESET"
      done < <(jq -r '.paths[]? | [.name, .path, (.desc // "")] | @tsv' <<< "$node")
    fi
    return 0
  }

  # A node and every declared topic below it, depth first.
  _help_render_all() {
    local node="$1" prefix="$2" child name
    _help_render "$node" "$prefix"
    name="$(jq -r '.name' <<< "$node")"
    while IFS= read -r child; do
      [ -n "$child" ] || continue
      printf '\n'
      _help_render_all "$child" "$prefix$name "
    done < <(jq -c '.topics[]?' <<< "$node")
  }

  # help_output [word ...] [--json]
  #
  #   help_output                  the tool's own screen, listing its topics
  #   help_output log              that topic's screen
  #   help_output shield vpn       a topic inside a topic
  #   help_output trash restore    no topic: the lines that begin with it
  #   help_output all              every declared screen, top level first
  #   help_output --json [word …]  the spec, or the node those words lead to
  #
  # Options among the words (-h, a stray --online) are skipped, so a
  # dispatcher can hand over its whole argument list unchanged.
  help_output() {
    local json=0 arg
    local -a words=()
    for arg in "$@"; do
      case "$arg" in
        --json) json=1 ;;
        --) break ;;
        -* | "") : ;;
        *) words+=("$arg") ;;
      esac
    done

    local root_name used=0 node="$MATRIX_HELP_SPEC" resolved i prefix=""
    root_name="$(jq -r '.name' <<< "$MATRIX_HELP_SPEC")"

    if [ "''${#words[@]}" -gt 0 ]; then
      resolved="$(_help_resolve "''${words[@]}")"
      used="''${resolved%%$'\t'*}"
      node="''${resolved#*$'\t'}"
    fi

    if [ "''${#words[@]}" -gt 0 ] && [ "$used" = 0 ]; then
      # `all` is only the whole tree when nothing is called that.
      if [ "''${#words[@]}" -eq 1 ] && [ "''${words[0]}" = all ]; then
        if [ "$json" -eq 1 ]; then
          printf '%s\n' "$MATRIX_HELP_SPEC"
        else
          _help_render_all "$MATRIX_HELP_SPEC" ""
        fi
        return 0
      fi
      fail "no help for: ''${words[*]}"
      printf 'try: %s --help\n' "$root_name" >&2
      return 1
    fi

    if [ "$json" -eq 1 ]; then
      printf '%s\n' "$node"
      return 0
    fi

    # The command line above the node: the tool, then every word used to
    # reach it except the node's own.
    if [ "$used" -gt 0 ]; then
      prefix="$root_name "
      for ((i = 0; i < used - 1; i++)); do prefix+="''${words[$i]} "; done
    fi
    _help_render "$node" "$prefix"
  }

  # --- log lines --------------------------------------------------------------
  #
  # One record shape for the whole repo. Every field is optional except service
  # and status, and an absent field is left out of the line entirely rather than
  # printed as an empty bracket:
  #
  #   [host] [date] [service] [command] [status] [name] [source] [target]
  #   [total] [size] [data] [log]
  #
  # The same fields go into the journal as MATRIX_* keys, so an entry can be
  # queried as well as read:
  #
  #   journalctl MATRIX_STATUS=fail MATRIX_SERVICE=sync-backup-manager
  #
  # Four statuses, and only four. Anything else — "clean", "seen", "crashed",
  # "running" — meant the same as one of these while making every reader learn a
  # per-service vocabulary before it could colour a line or count failures.

  # The kernel's own name for the machine, read by bash itself: `hostname` is
  # not in every tool's PATH (a service's PATH is only its runtimeInputs), and
  # a record without it said [host: unknown].
  MATRIX_LOG_HOST="''${MATRIX_LOG_HOST:-$(< /proc/sys/kernel/hostname)}"
  MATRIX_LOG_HOST="''${MATRIX_LOG_HOST:-''${HOSTNAME:-unknown}}"

  # started  work has begun and has not finished
  # success  it worked
  # warn     it worked, but something is worth knowing
  # fail     it did not work
  log_role_for() {
    case "$1" in
      started) printf 'plain' ;;
      success) printf 'success' ;;
      warn) printf 'warning' ;;
      fail) printf 'error' ;;
      # Not one of the four. Colour it as a warning rather than silently
      # pretending it is fine — a status outside the vocabulary is a bug in the
      # caller and should look like one.
      *) printf 'warning' ;;
    esac
  }

  # Bytes to the megabytes the record carries, one decimal place.
  log_size_mb() {
    local b="''${1:-}"
    if [ -z "$b" ] || [ -n "''${b//[0-9]/}" ]; then printf '''; return 0; fi
    printf '%s.%s' $(( b / 1048576 )) $(( (b % 1048576) * 10 / 1048576 ))
  }

  # --- the JSON record --------------------------------------------------------
  #
  # The same twelve fields, as one JSON object per line. This is what a log
  # FILE holds, and it is byte-compatible with the projection `matrix` applies
  # to a journald record — so a file record and a journal record reach the
  # renderer as the same thing and come out looking identical.
  #
  # Every key is always present, null when absent. A stable schema is worth
  # more than short lines here: `jq` over a file where a key sometimes exists
  # is how you end up with `null` bugs in every reader.

  # JSON string escaping in pure bash. Not jq: log_output is concatenated into
  # every tool in the repo, including the fct wrappers that stand in for
  # `rm`, and making all of them depend on jq to write a log line would be a
  # much bigger commitment than escaping five characters here.
  #
  # Backslash MUST be first — escaping it after the quotes would also double
  # the backslashes those escapes just introduced.
  _json_escape() {
    local s="''${1:-}"
    s="''${s//\\/\\\\}"
    s="''${s//\"/\\\"}"
    s="''${s//$'\n'/\\n}"
    s="''${s//$'\r'/\\r}"
    s="''${s//$'\t'/\\t}"
    printf '%s' "$s"
  }

  # One key. Empty becomes a real null rather than "", so a reader can tell
  # "no target" from "a target that is the empty string".
  _json_field() {
    if [ -z "''${2:-}" ]; then
      printf '"%s":null' "$1"
    else
      printf '"%s":"%s"' "$1" "$(_json_escape "$2")"
    fi
  }

  # The canonical record, in the field order the line renderer uses.
  #
  # `epoch` is the odd one out: it is the same instant as `date`, in seconds,
  # and it exists purely so records can be sorted. `matrix log` merges several
  # hosts' backlogs into one timeline, and it sorts journal records on
  # journald's own __REALTIME_TIMESTAMP — a plain number. Sorting file records
  # alongside them on an ISO string would mean teaching jq to parse a UTC
  # offset, which is a great deal of jq to avoid writing one more number here.
  log_record_json() {
    local host="$1" date="$2" service="$3" command="$4" status="$5" name="$6"
    local source="$7" target="$8" total="$9" size="''${10}" data="''${11}" log="''${12}"
    local epoch="''${13:-}" alert="''${14:-}"
    # alert only when set: most records are not alerts, and a field that is
    # always false would only make every line of every log longer.
    printf '{%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s%s}\n' \
      "$(_json_field host "$host")" \
      "$(_json_field date "$date")" \
      "$(_json_field service "$service")" \
      "$(_json_field command "$command")" \
      "$(_json_field status "$status")" \
      "$(_json_field name "$name")" \
      "$(_json_field source "$source")" \
      "$(_json_field target "$target")" \
      "$(_json_field total "$total")" \
      "$(_json_field size "$size")" \
      "$(_json_field data "$data")" \
      "$(_json_field log "$log")" \
      "$(_json_field epoch "$epoch")" \
      "''${alert:+,\"alert\":true}"
  }

  # Project any record onto the canonical shape, whatever it arrived as.
  #
  # Two inputs reach readers in this repo and both come through here:
  #
  #   a journald record   forty keys of cgroup paths and boot ids around the
  #                       twelve MATRIX_* ones we set
  #   a file record       already canonical, from log_record_json
  #
  # Handling both makes the projection idempotent, which is what lets a log
  # FILE and a log KIND be read by the same command: whichever a host produced,
  # the renderer downstream sees one shape.
  #
  # It lives here rather than in matrix.sh because matrix-logger needs exactly
  # this transformation too — it is what turns the journal entries it follows
  # into the JSON records it writes.
  log_json_projection() {
    jq -c '${import ./container-status-jq.nix}
    {
      host:    (.MATRIX_HOST // .host // ._HOSTNAME // "?"),
      date:    (.MATRIX_DATE // .date
                // (if .__REALTIME_TIMESTAMP
                    then (.__REALTIME_TIMESTAMP | tonumber / 1000000 | todate)
                    else null end)),
      service: (.MATRIX_SERVICE // .service // "systemd"),
      command: (.MATRIX_COMMAND // .command
                // ((._SYSTEMD_UNIT // .SYSLOG_IDENTIFIER // "") | sub("\\.service$"; ""))),
      status:  (.MATRIX_STATUS // container_status // .status
                // (if ((.PRIORITY // "6") | tonumber) <= 3 then "fail"
                    elif ((.PRIORITY // "6") | tonumber) == 4 then "warn"
                    else "success" end)),
      name:    (.MATRIX_NAME // .name),
      source:  (.MATRIX_SOURCE // .source),
      target:  (.MATRIX_TARGET // .target),
      total:   (.MATRIX_TOTAL // .total),
      size:    (.MATRIX_SIZE // .size),
      data:    (.MATRIX_DATA // .data),
      log:     (.MATRIX_LOG // .log
                // (if (.MATRIX_STATUS // .status) then null else .MESSAGE end)),
      epoch:   (.epoch
                // (if .__REALTIME_TIMESTAMP
                    then (.__REALTIME_TIMESTAMP | tonumber / 1000000 | floor | tostring)
                    else null end))
    } + (if (.MATRIX_ALERT // .alert) then {alert: true} else {} end)'
  }

  # log_output --service sync-backup-manager --status success [--command borg] [--name x]
  #            [--source /a] [--target /b] [--total 12] [--size 2621440]
  #            [--data "k=v k=v"] [--log "free text"]
  #            [--host h] [--date iso] [--journal --tag matrix-sync-backup-manager]
  #            [--file /var/log/matrix/sync-backup-manager.json] [--alert]
  #
  # --size takes bytes and is rendered as megabytes; --total is a plain count.
  # --alert marks a record worth a desktop popup (a run that started or
  # finished doing real work, or failed); `matrix log <kind> --alerts`
  # shows only those.
  #
  # Three sinks, and they are independent:
  #
  #   stdout    the rendered line, when neither of the others is asked for
  #   --journal a structured journald entry, via `logger --journald`
  #   --file    one JSON record appended to a path
  #
  # --file defaults to $MATRIX_LOG_FILE, which is how a module turns the file
  # sink on for everything it logs: set the variable once in its mkApp
  # preamble and every existing log_output call in that tool starts writing
  # the file too, with no call site touched.
  log_output() {
    local service="" status="" command="" name="" source="" target=""
    local total="" size="" data="" log="" host="$MATRIX_LOG_HOST" date=""
    local size_mb_in=""
    local journal=0 tag="" role="" color="" alert=""
    local file="''${MATRIX_LOG_FILE:-}"

    # Shadow the palette for this call. Whether it survives depends on where
    # this write is going, which is not known until the arguments are parsed.
    local C_RESET="$C_RESET" C_BOLD="$C_BOLD" C_DIM="$C_DIM"
    local C_ACCENT="$C_ACCENT" C_SUCCESS="$C_SUCCESS" C_ERROR="$C_ERROR"
    local C_WARNING="$C_WARNING" C_MUTED="$C_MUTED" C_INFO="$C_INFO"

    while [ "$#" -gt 0 ]; do
      case "$1" in
        --service) service="$2"; shift 2 ;;
        --status)  status="$2";  shift 2 ;;
        --command) command="$2"; shift 2 ;;
        --name)    name="$2";    shift 2 ;;
        --source)  source="$2";  shift 2 ;;
        --target)  target="$2";  shift 2 ;;
        --total)   total="$2";   shift 2 ;;
        --size)    size="$2";    shift 2 ;;
        # Already-rendered megabytes, for rebuilding a line read back out of
        # the journal — MATRIX_SIZE holds MB, so feeding it to --size would
        # divide by 1048576 a second time and report 0.0 for everything.
        --size-mb) size_mb_in="$2"; shift 2 ;;
        --data)    data="$2";    shift 2 ;;
        --log)     log="$2";     shift 2 ;;
        --host)    host="$2";    shift 2 ;;
        --date)    date="$2";    shift 2 ;;
        --role)    role="$2";    shift 2 ;;
        --journal) journal=1;    shift ;;
        --alert)   alert=1;      shift ;;
        --file)    file="$2";    shift 2 ;;
        --tag)     tag="$2";     shift 2 ;;
        *) shift ;;
      esac
    done

    # A journal entry is never a terminal, so its MESSAGE must be plain — an
    # escape stored in the journal is noise every reader then has to strip.
    if [ "$journal" -eq 1 ]; then
      C_RESET="" C_BOLD="" C_DIM=""
      C_ACCENT="" C_SUCCESS="" C_ERROR="" C_WARNING="" C_MUTED="" C_INFO=""
    else
      printer_colors_off_unless_tty
    fi

    # One `date` call, used twice: taking the seconds and formatting from the
    # same value means the record's `date` and `epoch` cannot disagree, which
    # two separate calls either side of a second boundary would allow.
    #
    # A caller-supplied --date leaves epoch empty. That is a record being
    # shown again rather than written for the first time, which never goes to
    # a file, so there is nothing to sort.
    local epoch=""
    if [ -z "$date" ]; then
      epoch="$(date +%s)"
      date="$(date -Iseconds -d "@$epoch")"
    fi
    [ -n "$role" ] || role="$(log_role_for "$status")"
    color="$(color_for "$role")"

    local size_mb
    if [ -n "$size_mb_in" ]; then size_mb="$size_mb_in"; else size_mb="$(log_size_mb "$size")"; fi

    # The file sink, written from the raw values rather than from the rendered
    # line — a file holds records, not decorated text, and `matrix log` colours
    # them itself at read time exactly as it colours journal records.
    #
    # A single `>>` is O_APPEND, so concurrent writers — every fct wrapper
    # you have running at once, all four sync-backup-manager pairs firing on the same
    # timer — interleave whole lines instead of corrupting each other, as long
    # as a record stays under PIPE_BUF. That is the accepted limit here.
    if [ -n "$file" ]; then
      [ -d "''${file%/*}" ] || mkdir -p "''${file%/*}" 2>/dev/null || true
      log_record_json "$host" "$date" "$service" "$command" "$status" "$name" \
        "$source" "$target" "$total" "$size_mb" "$data" "$log" "$epoch" "$alert" \
        >> "$file" 2>/dev/null || true
    fi

    # Every present field as its own bracket, in a fixed order, and each one
    # names itself: [host: mjolnir] rather than a bare [mjolnir]. Absent fields
    # vanish rather than leaving [] behind, so a short record stays short.
    #
    # The label is what makes a record with a lot of fields readable. Without
    # it a line was a row of brackets whose meaning you had to know positionally
    # — and positional reading breaks the moment a field in the middle is empty
    # and drops out, which is most records.
    #
    # Brackets and label take C_DIM so they recede; the value keeps the colour
    # that carries the meaning.
    local line=""
    _f() {
      [ -n "$3" ] || return 0
      # Braces around C_DIM for the same reason log_recolor needs them below:
      # "$C_DIM[" parses as an array index and shellcheck fails the build.
      line="$line ''${C_DIM}[$2: $C_RESET$1$3''${C_DIM}]$C_RESET"
      return 0
    }

    # Colour carries meaning here rather than decorating: which machine, how
    # long ago, what it was, how it went. Uncoloured fields were what made a
    # long line hard to scan — the eye had nothing to anchor on between the
    # host at the start and the status in the middle.
    _f "$C_ACCENT" host "$host"
    _f "$C_DIM" date "$(relative_time "$date")"
    _f "$C_INFO" service "$service"
    _f "$C_MUTED" command "$command"
    _f "$C_BOLD$color" status "$status"
    _f "$C_BOLD" name "$name"
    # Source muted and target accented, so a line reads origin → destination
    # at a glance instead of as two identical-looking paths.
    _f "$C_MUTED" source "$source"
    _f "$C_ACCENT" target "$target"
    _f "$C_INFO" total "$total"
    _f "$C_INFO" size "''${size_mb:+$size_mb MB}"
    _f "$C_MUTED" data "$data"
    _f "$color" log "$log"

    line="''${line# }"

    if [ "$journal" -eq 0 ]; then
      printf '%s\n' "$line"
      return 0
    fi

    # Structured journal entry: the readable line as MESSAGE, every field as a
    # key. `logger --journald` speaks the native protocol; plain stdout would
    # give journald one opaque string and nothing to query.
    local priority
    case "$role" in
      error) priority=3 ;;
      warning) priority=4 ;;
      *) priority=6 ;;
    esac

    {
      printf 'MESSAGE=%s\n' "$line"
      printf 'PRIORITY=%s\n' "$priority"
      [ -n "$tag" ] && printf 'SYSLOG_IDENTIFIER=%s\n' "$tag"
      printf 'MATRIX_HOST=%s\n' "$host"
      printf 'MATRIX_DATE=%s\n' "$date"
      printf 'MATRIX_SERVICE=%s\n' "$service"
      printf 'MATRIX_STATUS=%s\n' "$status"
      [ -n "$command" ] && printf 'MATRIX_COMMAND=%s\n' "$command"
      [ -n "$name" ] && printf 'MATRIX_NAME=%s\n' "$name"
      [ -n "$source" ] && printf 'MATRIX_SOURCE=%s\n' "$source"
      [ -n "$target" ] && printf 'MATRIX_TARGET=%s\n' "$target"
      [ -n "$total" ] && printf 'MATRIX_TOTAL=%s\n' "$total"
      [ -n "$size_mb" ] && printf 'MATRIX_SIZE=%s\n' "$size_mb"
      [ -n "$data" ] && printf 'MATRIX_DATA=%s\n' "$data"
      [ -n "$log" ] && printf 'MATRIX_LOG=%s\n' "$log"
      [ -n "$alert" ] && printf 'MATRIX_ALERT=1\n'
      # The conditionals above are the last statements in this group, and an
      # absent field makes the group exit non-zero. Under `set -o pipefail` that
      # reads as "logger failed" and fires the fallback, so the entry lands in
      # the journal AND on stdout, where systemd captures it a second time.
      :
    } | logger --journald 2>/dev/null || printf '%s\n' "$line"
  }

  # Re-apply colour to a line read back out of the journal. systemd captured it
  # from a pipe, so the escapes were stripped at write time.
  #
  # Only the status bracket needs finding: it is the first field whose contents
  # are one of the four statuses, and everything else keeps the colour it had.
  log_recolor() {
    local line="$1" status="" role color

    case "$line" in
      "["*"]"*) : ;;
      *) printf '%s\n' "$line"; return 0 ;;
    esac

    # Keyed on the labelled bracket the renderer writes — [status: fail], not
    # a bare [fail]. The label is what makes this unambiguous: a path or a
    # message containing the word "fail" in square brackets no longer collides
    # with the one field this is looking for.
    for status in started success warn fail; do
      case "$line" in
        *"[status: $status]"*)
          role="$(log_role_for "$status")"
          color="$(color_for "$role")"
          # Braces around color: "$color[" parses as an array index.
          printf '%s\n' "''${line//\[status: $status\]/''${color}[status: $status]$C_RESET}"
          return 0
          ;;
      esac
    done

    printf '%s\n' "$line"
  }

  # matrix log and security-manager do their formatting inside a `setsid --fork bash -c`
  # subshell — a new bash that inherits the environment but not the function
  # table. The full call chain has to be exported or the reader dies with
  # "command not found" on every line.
  export -f log_output log_recolor log_role_for log_size_mb color_for \
    log_record_json log_json_projection _json_escape _json_field \
    printer_use_color printer_colors_off_unless_tty relative_time \
    _tbl_pad visible_width _repeat 2>/dev/null || true
''
