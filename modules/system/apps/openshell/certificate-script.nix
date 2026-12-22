# certificate-script — the shell script behind matrix-openshell-certificate.
#
# Copies the OpenShell gateway's client certificate from the server's home,
# which matrix/system/ssh.nix shows at /mnt/ssh-<server>, into this
# user's openshell folder, when it is missing or the server made new ones.
# While the server is away it does nothing and the timer tries again.
#
# default.nix puts the values it uses before it: server, source, target.
# Inside this Nix string, '' is written ''' and ${ is written ''${.
{ ... }:

''
  # Opening the folder mounts it (at most 15 seconds); with the server away
  # ssh-link has stopped its automount and the folder is simply empty.
  if ! timeout 30 test -r "$source/tls.key"; then
    echo "No client certificate at $source ($server away, or its gateway not started yet); trying again later."
    exit 0
  fi

  mkdir -p "$target"
  chmod 700 "$target"
  changed=0
  for file in ca.crt tls.crt tls.key; do
    if ! cmp -s "$source/$file" "$target/$file"; then
      install -m 600 "$source/$file" "$target/$file.new"
      mv -f "$target/$file.new" "$target/$file"
      changed=1
    fi
  done

  if [ "$changed" = 1 ]; then
    echo "Copied the client certificate of $server's gateway to $target"
  fi
''
