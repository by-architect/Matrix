# pmc limited nix-instantiate --eval --strict tests/synapse-push-test.nix
# Evaluate the two server modules without a vault, Docker or a running phone.
let
  lib = import <nixpkgs/lib>;
  host = "matrix.example.org";
  gateway = "matrix-server-synapse-ntfy-proxy";
  web = "matrix-server-synapse-https-proxy";
  server = { ntfy ? { }, synapse ? { } }:
    (lib.evalModules {
      modules = [
        ../modules/server/synapse
        # Only the outputs under test need NixOS options. Keep the generated
        # homeserver.yaml as text so the test checks what Synapse reads.
        {
          _module.check = false;
          _module.args.pkgs.writeText = _: text: text;
          services.synapse = {
            user = "test";
            address = "100.70.0.1";
            dnsName = host;
            serverName = host;
            publicBaseUrl = "https://${host}";
            tailscaleServe = true;
            database = { name = ""; user = ""; password = ""; };
            registrationSharedSecret = "";
            macaroonSecretKey = "";
            formSecret = "";
          } // synapse;
        }
        {
          options = {
            systemd.package = lib.mkOption { default = "/systemd"; };
            systemd.sockets = lib.mkOption { type = lib.types.attrsOf lib.types.attrs; default = { }; };
            systemd.services = lib.mkOption { type = lib.types.attrsOf lib.types.attrs; };
            virtualisation.oci-containers.containers = lib.mkOption { type = lib.types.attrsOf lib.types.attrs; };
          };
        }
      ] ++ lib.optionals (ntfy != null) [
        ../modules/server/ntfy
        ({ config, ... }: {
          services.ntfy = {
            user = "test";
            tailscaleServe = true;
            baseUrl = "https://${host}:${toString config.services.ntfy.tailscaleServePort}";
          } // ntfy;
        })
      ];
    }).config;
  local = server { };
  custom = server {
    ntfy.tailscaleServePort = 10000;
    synapse.containerHttpsAddress = "172.20.0.1";
  };
  container = local.virtualisation.oci-containers.containers.matrix-server-synapse;
  yaml = lib.findFirst (lib.hasSuffix ":/config/homeserver.yaml:ro") "" container.volumes;
  proxy = cfg: name: address: port:
    cfg.systemd.sockets.${name}.listenStreams == [ "${address}:${port}" ]
    && cfg.systemd.services.${name}.serviceConfig.ExecStart
      == "/systemd/lib/systemd/systemd-socket-proxyd 100.70.0.1:${port}";
  noGateway = cfg:
    !(cfg.systemd.sockets ? ${gateway}) && !(cfg.systemd.services ? ${gateway})
    && cfg.services.synapse.ipRangeWhitelist == [ "100.64.0.0/10" ];
in
assert builtins.elem "--add-host=${host}:172.17.0.1" container.extraOptions;
assert proxy local web "172.17.0.1" "443";
assert proxy local gateway "172.17.0.1" "8443";
assert lib.hasInfix "ip_range_whitelist:\n  - '100.64.0.0/10'\n  - '172.17.0.1/32'\n" yaml;
assert local.services.synapse.ipRangeWhitelist == [ "100.64.0.0/10" "172.17.0.1/32" ];
assert proxy custom gateway "172.20.0.1" "10000";
assert custom.services.synapse.ipRangeWhitelist == [ "100.64.0.0/10" "172.20.0.1/32" ];
assert (server { synapse.ipRangeWhitelist = [ ]; }).services.synapse.ipRangeWhitelist == [ ];
assert !((server { ntfy.tailscaleServePort = 443; }).systemd.sockets ? ${gateway});
assert noGateway (server { ntfy = null; });
assert noGateway (server { ntfy.tailscaleServe = false; });
assert noGateway (server { ntfy.baseUrl = "https://other.example.org:8443"; });
assert noGateway (server { synapse.tailscaleServe = false; });
assert noGateway (server { synapse.dnsName = "other.example.org"; });
true
