# Run in the project sandbox after the owner instructions have been refreshed.
# Keep one copy on the project's private volume. Only manage links to that copy.
''
  set -euo pipefail
  shopt -s nullglob
  umask 077
  data=$1
  pool="$data/.pm-skills"
  if [[ -L $pool || $(realpath -m -- "$pool") != "$pool" || ( -e $pool && ! -f $pool/.managed ) ]]; then
    echo "pm shell: $pool already exists outside pm" >&2
    exit 1
  fi

  # Prepare every file before replacing the last successful selection.
  work=$(mktemp -d "$data/.pm-skills.XXXXXXXX")
  trap 'rm -rf -- "$work"' EXIT
  mkdir "$work/new"
  touch "$work/new/.managed"
  while IFS=$'\t' read -r mode file contents; do
    mkdir -p "$work/new/''${file%/*}"
    printf '%s' "$contents" | base64 --decode > "$work/new/$file"
    chmod "$mode" "$work/new/$file"
  done
  if [[ -d $pool ]]; then
    mv -T --exchange "$work/new" "$pool"
  else
    mv -T "$work/new" "$pool"
  fi

  for agent in codex claude; do
    dir="$data/$agent/skills"
    rules="$data/$agent/AGENTS.md"
    if [[ $agent == claude ]]; then rules="$data/$agent/CLAUDE.md"; fi
    if [[ -L $rules || -L $dir || $(realpath -m -- "$dir") != "$dir" ]]; then
      echo "pm shell: skipping $agent skills because its instructions or skill folder are linked" >&2
      continue
    fi
    mkdir -p "$dir"
    for link in "$dir"/*; do
      target="$pool/''${link##*/}"
      if [[ -L $link && $(readlink "$link") == "$target" && ! -e $target ]]; then
        unlink "$link"
      fi
    done
    for target in "$pool"/*; do
      name=''${target##*/}
      link="$dir/$name"
      if [[ ! -e $link && ! -L $link ]]; then
        ln -sT "$target" "$link"
      elif [[ ! -L $link || $(readlink "$link") != "$target" ]]; then
        echo "pm shell: keeping existing $agent skill $name" >&2
        continue
      fi
      # Make selected guidance apply even without a matching prompt.
      printf '\nRead and apply the selected project skill at %s/SKILL.md\n' "$link" >> "$rules"
    done
  done
''
