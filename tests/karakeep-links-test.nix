# Check the installed collector settings without a vault or a running server.
let
  lib = import <nixpkgs/lib>;
  pkgs = {
    docker = "/docker";
    python3.withPackages = _: "/python";
    writeText = name: text: if name == "karakeep-links.json" then text else name;
    runCommand = _: _: script:
      assert lib.hasInfix "$out/message_log.py" script;
      assert lib.hasInfix "$out/nextcloud_media.py" script;
      "/src";
  };
  collector = ../modules/server/synapse/karakeep-links.nix;
  host = import ../hosts/mjolnir;
  address = "https://cloud.example.invalid";
  settings = host ((builtins.mapAttrs (_: _: { }) (builtins.functionArgs host)) // {
    inherit pkgs lib;
    config.virtualisation.oci-containers.containers.matrix-server-nextcloud.environment.OVERWRITECLIURL = address;
  });
  render = nextcloudUrl:
    let
      cfg = (lib.evalModules {
        modules = [
          collector
          { options.systemd.services = lib.mkOption { type = lib.types.attrsOf lib.types.attrs; }; }
          {
            _module.check = false;
            _module.args.pkgs = pkgs;
            services.karakeep.apiKey = "unused";
            services.synapse = {
              user = "sample";
              serverName = "example.invalid";
              database = { user = "sample"; password = ""; name = "test"; };
              logPath = "/unused";
              logSources = [ "sms" ];
              logMediaPath = if nextcloudUrl == null then null else "/storage/Photos";
              karakeepLinks = lib.optionalAttrs (nextcloudUrl != null) { inherit nextcloudUrl; };
            };
          }
        ];
      }).config;
      unit = cfg.systemd.services.matrix-server-synapse-karakeep-links;
      command = unit.serviceConfig.ExecStart;
    in {
      inherit (unit) path after;
      config = builtins.fromJSON (lib.removePrefix "/python/bin/python3 /src/collector.py " command);
    };
  direct = render null;
  linked = render settings.services.synapse.karakeepLinks.nextcloudUrl;
in
assert builtins.elem collector settings.imports;
assert direct.config.nextcloudUrl == null && direct.path == [ ];
assert linked.config.nextcloudUrl == address;
assert linked.config.mediaPath == "/storage/Photos";
assert builtins.attrNames linked.config.sources == [ "sms" ];
assert linked.path == [ "/docker" ];
assert builtins.elem "docker-matrix-server-nextcloud.service" linked.after;
true
