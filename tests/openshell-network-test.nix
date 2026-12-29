# pmc limited nix-build tests/openshell-network-test.nix --no-out-link
# Exercise the image's actual entry scripts and relay with a loopback peer.
{ pkgs ? import <nixpkgs> { } }:
let
  network = (import ../modules/server/openshell {
    inherit pkgs;
    inherit (pkgs) lib;
    pkgs-unstable = pkgs;
    config = { };
  }).config.lib.openshellNetwork;
  localRelay = builtins.replaceStrings
    [ "TCP4:host.openshell.internal:3129" ] [ "TCP4:127.0.0.1:13129" ]
    network.startJavaProxy;
  profile = binary: host: (network.projectProvider "test-${binary}" {
    inherit binary host;
    item = "test";
    keyVariable = "TEST_TOKEN";
    header = "authorization";
  }).profile;
  github = profile "gh" "api.github.com";
  gitlab = profile "glab" "gitlab.com";
  rest = host: { inherit host; port = 443; protocol = "rest"; access = "full"; enforcement = "enforce"; };
  # Exercise the real setup and model checks with no credentials or upstream requests.
  cli = pkgs.writeShellScriptBin "openshell" ''
    set -eu
    case "$1 $2" in
      "status -g") echo '{"status":"connected","authentication":{"status":"authenticated"}}' ;;
      "profile export"|"provider get") exit 1 ;;
      "profile import") exit 0 ;;
      "provider create") test ! -e reject-provider ;;
      "sandbox delete") echo "$3" >>deleted ;;
      "sandbox create")
        echo "$4" >>asked
        case "$4" in
          check-claude)
            if test -e reject-claude; then
              echo "API Error: 503 auth_unavailable: OAuth authentication is currently not allowed for this organization."
              exit 1
            fi ;;
          check-codex)
            if test -e wrong-answer; then echo 17357; exit 0; fi ;;
          *) exit 90 ;;
        esac
        echo 7357 ;;
      *) exit 91 ;;
    esac
  '';
  settings = ''
    gateway="test"
    state_dir="$PWD/model-state"
  '';
  setup = pkgs.writeShellApplication {
    name = "test-setup";
    runtimeInputs = [ cli pkgs.jq ];
    text = settings + ''
      endpoint="local" tls_dir=unused user_name="test" user_group="test" user_home="$PWD/home"
      providers=("claude claude-api $PWD/gh.json TEST_KEY" "codex codex-api $PWD/gh.json TEST_KEY")
      export TEST_KEY=unused
      install() { :; }
      runuser() { :; }
      chmod() { :; }
    '' + import ../modules/server/openshell/setup-script.nix { };
  };
  check = pkgs.writeShellApplication {
    name = "test-check";
    runtimeInputs = [ cli pkgs.coreutils pkgs.gnugrep ];
    text = settings + ''
      image_ref=test-image
    '' + import ../modules/server/openshell/check-script.nix { };
  };
in
# Every tool can use the proxy. Only the signed-in tools get full API
# access with their own credentials, including GitHub Projects mutations.
assert network.networkRule.binaries == [ { path = "/**"; } ];
assert github.endpoints == [
  (rest "api.github.com")
  ((rest "api.github.com") // { protocol = "graphql"; path = "/graphql"; })
];
assert gitlab.endpoints == [ (rest "gitlab.com") ];
assert github.binaries == [ "/nix/store/*-gh-*/bin/gh" "/nix/store/*-gh-*/bin/.gh-wrapped" ];
assert gitlab.binaries == [ "/nix/store/*-glab-*/bin/glab" "/nix/store/*-glab-*/bin/.glab-wrapped" ];
pkgs.runCommand "openshell-network-test" { nativeBuildInputs = [ pkgs.python3 pkgs.jq ]; } ''
  set -eu

  # A gateway may already have working sign-ins when the vault is offline.
  # Update its old policy once, without replacing the provider or its key.
  echo ${pkgs.lib.escapeShellArg (builtins.toJSON github)} > gh.json
  for attempt in 1 2; do
    (
      set -- project-credentials
      gateway=test
      state_dir="$PWD/state"
      user_name=test
      providers=("codex agent unused AGENT_TOKEN" "test-gh test-gh-api $PWD/gh.json TEST_TOKEN test")
      runuser() { return 1; }
      openshell() {
        case "$1 $2" in
          "status -g") echo '{"status":"connected","authentication":{"status":"authenticated"}}' ;;
          "profile export") echo '{"resource_version":42,"endpoints":[{"access":"read-only"}]}' ;;
          "profile update")
            jq -e '.resource_version == 42 and all(.endpoints[]; .access == "full")' "$5"
            echo "$3" >>updates
            ;;
          "provider get") return 0 ;;
          *) exit 1 ;;
        esac
      }
      ${import ../modules/server/openshell/setup-script.nix { }}
    )
  done
  test "$(cat updates)" = test-gh-api

  # Local provisioning still fails loudly. A rejected Claude login must not
  # prevent Codex from running or mark the failed check as successful.
  mkdir model-state
  touch reject-provider
  if ${pkgs.lib.getExe setup}; then exit 1; fi
  rm reject-provider
  touch reject-claude
  ${pkgs.lib.getExe setup}
  test ! -e asked
  ${pkgs.lib.getExe check} 2>warnings
  grep -F 'Claude Code check failed' warnings
  grep -F auth_unavailable warnings
  test ! -e model-state/check-claude.sha256
  test -s model-state/check-codex.sha256
  test "$(grep -cx check-claude deleted)" = 2
  test "$(grep -cx check-codex deleted)" = 2
  rm reject-claude
  ${pkgs.lib.getExe check}
  test -s model-state/check-claude.sha256
  ${pkgs.lib.getExe check}
  test "$(grep -cx check-claude asked)" = 2
  test "$(grep -cx check-codex asked)" = 1

  # Only the changed provider is due again. A wrong answer must be retried.
  echo changed >model-state/profile-codex-api.sha256
  touch wrong-answer
  ${pkgs.lib.getExe check} 2>warnings
  grep -F 'Codex check failed' warnings
  rm wrong-answer
  ${pkgs.lib.getExe check}
  test "$(grep -cx check-claude asked)" = 2
  test "$(grep -cx check-codex asked)" = 3

  mkdir -p bin etc/openshell
  ln -s ${pkgs.bashInteractive}/bin/bash bin/bash
  ${network.networkSetup false}
  direct=$(./etc/openshell/bash -c 'echo "$JAVA_TOOL_OPTIONS"')
  [[ "$direct" == *"-Dhttps.proxyHost=host.openshell.internal "* ]]

  # Stand in for each agent with a shell that can run a child program
  # through the same launcher, without signing in to a model service.
  for tool in bash claude codex; do
    ln -sfn ${pkgs.bashInteractive}/bin/bash "bin/$tool"
  done
  ${network.networkSetup true}
  # The project launcher supplies no proxy copies when networking is off.
  env -i ./etc/openshell/bash -c '[[ ! -v JAVA_TOOL_OPTIONS && ! -v https_proxy && ! -v all_proxy ]]'
  (
    ${network.networkExports true}
    ${localRelay}
    [[ ! -v JAVA_TOOL_OPTIONS && ! -v https_proxy && ! -v all_proxy ]]
    test -z "$(jobs -pr)"
  )

  export ${pkgs.lib.escapeShellArgs (map (setting: "PROJECT_PROXY_${setting}") network.networkEnv)}
  for agent in claude codex; do
    test "$(./etc/openshell/"$agent" -c 'printenv https_proxy')" = http://host.openshell.internal:3129
    test "$(./etc/openshell/"$agent" -c 'printenv all_proxy')" = socks5h://host.openshell.internal:3129
  done
  # Removing just Java's proxy leaves downloads by other tools working.
  (
    unset PROJECT_PROXY_JAVA_TOOL_OPTIONS
    ./etc/openshell/bash -c '[[ ! -v JAVA_TOOL_OPTIONS && -n "$https_proxy" ]]'
    ${network.networkExports true}
    ${localRelay}
    [[ ! -v JAVA_TOOL_OPTIONS && -n "$https_proxy" ]]
    test -z "$(jobs -pr)"
  )
  from_shell=$(./etc/openshell/bash -c 'echo "$JAVA_TOOL_OPTIONS"')
  [[ "$from_shell" == *"-Dhttps.proxyHost=127.0.0.1 "* ]]
  [[ "$from_shell" == *"-Dhttp.proxyHost=127.0.0.1 "* ]]
  test "$(JAVA_TOOL_OPTIONS=-Dcustom=true ./etc/openshell/bash -c 'echo "$JAVA_TOOL_OPTIONS"')" = -Dcustom=true
  # pm shell supplies the original defaults even when reconnecting to old images.
  test "$(env ${pkgs.lib.escapeShellArgs network.networkEnv} ./etc/openshell/bash -c 'echo "$JAVA_TOOL_OPTIONS"')" = "$from_shell"

  ${network.networkExports true}
  ${localRelay}
  listener=$!
  trap 'kill "$listener" 2>/dev/null || true' EXIT
  test "$JAVA_TOOL_OPTIONS" = "$from_shell"
  test "$https_proxy" = http://host.openshell.internal:3129
  test "$all_proxy" = socks5h://host.openshell.internal:3129

  python3 - <<'PY'
  import select
  import socket

  with socket.create_server(("127.0.0.1", 13129)) as upstream:
      upstream.settimeout(5)
      clients = []
      for _ in range(2):
          # The 65th client must wait for a free slot even when the host
          # could accept more. Other programs still have 32 streams to use.
          for _ in range(65):
              clients.append(socket.create_connection(("127.0.0.1", 3129), timeout=5))
          peers = [upstream.accept()[0] for _ in range(64)]
          assert not select.select([upstream], [], [], 0.2)[0]
          for peer in peers:
              peer.sendall(b"x")
              peer.shutdown(socket.SHUT_WR)
          waiting, _ = upstream.accept()
          waiting.sendall(b"x")
          waiting.shutdown(socket.SHUT_WR)
          # Keep all 130 clients open across both batches. Every host
          # connection must still be released when the host closes its end.
          peers.append(waiting)
          for peer in peers:
              peer.settimeout(5)
              assert peer.recv(1) == b""
              peer.close()
      for client in clients:
          assert client.recv(1) == b"x"
          assert client.recv(1) == b""
          client.close()
  PY
  touch "$out"
''
