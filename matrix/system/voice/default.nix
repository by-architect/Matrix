# voice — talk to the agent: a recording in, the answer spoken back.
#
# How it works:
#   1. voice_server.py listens on the tailnet address. The phone app (the
#      stripped-down Dicio) posts what was said to /v1/ask.
#   2. faster-whisper turns the recording into text here, on this machine
#      (`stt.model`, Turkish and English by default; the model is downloaded
#      once into /var/lib/matrix-voice).
#   3. The text goes to the agent (modules/server/agent: Claude through
#      CLIProxyAPI, with every agent tool, as in the assistant room), asked to
#      answer in a few short sentences in the language that was spoken. When
#      the Claude subscription's limit is used up, the answer is "limit
#      reached" and when it resets.
#   4. Piper speaks the answer here, with that language's voice
#      (`tts.voices`, pinned in the Nix store), and the phone plays it.
#   5. Only the Matrix's machines may ask, by their tailnet address
#      (WireGuard has already proven who they are); `token`, from the
#      vault, adds an access key on top.
#   6. /v1/transcribe is step 2 alone, a recording in and its text out: the
#      agent tools (agent-tools' `transcribe`) read voice messages with it.
#
# Use it:      import it in a host: imports = [ …/matrix/system/voice ];
#              (it brings the agent with it)
# Try it:      curl -s -X POST --data-binary @question.wav \
#                http://<this host>:8013/v1/ask | jq '.transcript, .answer'
{ config, pkgs, lib, ... }:

let
  cfg = config.services.voice;
  net = (import ../../helpers/network-helper.nix { }).forHost config.networking.hostName;   # every machine's address; net.self is this one

  stateDir = "/var/lib/matrix-voice";

  # Piper voices from rhasspy/piper-voices v1.0.0, pinned. The model needs
  # its .onnx.json beside it under the same name, so each is a folder of two.
  knownVoices = {
    "tr_TR-dfki-medium" = { dir = "tr/tr_TR/dfki/medium"; onnx = "2844717f524ab965d3fe86e60562cbb601d3e456836efcc2196cc3a14112a8fb"; json = "13ebd7810f1b61b5027583cf3131a0a233b6ea81c38f2200ebc4ff41c3cca039"; };
    "tr_TR-fahrettin-medium" = { dir = "tr/tr_TR/fahrettin/medium"; onnx = "39081c47270180e8a0dfac69b07bf329fb6d039fcc1279dbe26c2daf2848b190"; json = "93741b234acc5f123430a0e343f619e01cfda6b1dc0970ee80bce7da22b1a09b"; };
    "tr_TR-fettah-medium" = { dir = "tr/tr_TR/fettah/medium"; onnx = "5d14d5222f36aea2b8fc8dba097fcb18dcf8f5b33e5b2aa76b5e0b44602aa8d7"; json = "0738ecd770d4102fa967a784ae89f64d846b1b5f104076e410c978fefa70b3e7"; };
    "en_US-lessac-medium" = { dir = "en/en_US/lessac/medium"; onnx = "5efe09e69902187827af646e1a6e9d269dee769f9877d17b16b1b46eeaaf019f"; json = "efe19c417bed055f2d69908248c6ba650fa135bc868b0e6abb3da181dab690a0"; };
    "en_US-amy-medium" = { dir = "en/en_US/amy/medium"; onnx = "b3a6e47b57b8c7fbe6a0ce2518161a50f59a9cdd8a50835c02cb02bdd6206c18"; json = "95a23eb4d42909d38df73bb9ac7f45f597dbfcde2d1bf9526fdeaf5466977d77"; };
  };

  voiceUrl = v: name: ext: "https://huggingface.co/rhasspy/piper-voices/resolve/v1.0.0/${v.dir}/${name}.${ext}";
  voiceFolder = name:
    let v = knownVoices.${name}; in
    pkgs.linkFarm "piper-voice-${name}" [
      { name = "${name}.onnx"; path = pkgs.fetchurl { url = voiceUrl v name "onnx"; sha256 = v.onnx; }; }
      { name = "${name}.onnx.json"; path = pkgs.fetchurl { url = voiceUrl v name "onnx.json"; sha256 = v.json; }; }
    ];
  unknownVoices = lib.filter (name: !(knownVoices ? ${name})) (lib.attrValues cfg.tts.voices);

  allowedAddresses = lib.unique (
    lib.concatMap (name: lib.optional (net.hosts ? ${name}) net.hosts.${name}.ip) cfg.allowedHosts
    ++ cfg.extraAllowedAddresses);

  voiceConfig = pkgs.writeText "matrix-voice.json" (builtins.toJSON {
    inherit (cfg) address port;
    inherit allowedAddresses;
    agent = config.services.agent.settings;
    conversationsPath = "${stateDir}/conversations";
    token = cfg.token;
    stt = {
      inherit (cfg.stt) model device computeType languages beamSize prompt cpuThreads;
      modelDir = "${stateDir}/models";
    };
    tts = {
      voices = lib.mapAttrs (_: name: "${voiceFolder name}/${name}.onnx")
        (lib.filterAttrs (_: name: knownVoices ? ${name}) cfg.tts.voices);
      inherit (cfg.tts) maxSpokenChars lengthScale;
    };
  });

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ps.faster-whisper ]);

  # The server beside the agent it imports.
  src = pkgs.runCommand "matrix-voice-src" { } ''
    mkdir -p $out
    cp ${./voice_server.py} $out/voice_server.py
    cp ${config.services.agent.src}/* $out/
  '';
in
{
  imports = [
    ../../../modules/server/agent ../../../modules/server/common.nix   # the shared AppData/server folder
    (lib.mkRemovedOptionModule [ "services" "voice" "workspace" ]
      "AnythingLLM is gone: the agent's model and prompt are services.agent.model and services.agent.prompt.")
    (lib.mkRemovedOptionModule [ "services" "voice" "apiUrl" ]
      "AnythingLLM is gone: the agent asks CLIProxyAPI (services.agent.endpoint).")
    (lib.mkRemovedOptionModule [ "services" "voice" "apiKey" ]
      "AnythingLLM is gone: the agent sends CLIProxyAPI's key (services.agent.apiKey).")
    (lib.mkRemovedOptionModule [ "services" "voice" "httpTimeout" ]
      "One model round's time limit is services.agent.httpTimeout.")
  ];
  options.services.voice = {
    port = lib.mkOption {
      type = lib.types.port;
      default = 8013;
      description = "Port the voice service listens on (type it into the phone app with the address).";
    };

    address = lib.mkOption {
      type = lib.types.str;
      default = net.self.ip or "127.0.0.1";
      defaultText = lib.literalExpression "this host's Tailscale address";
      description = "Address it listens on: the tailnet one, so nothing on the home network reaches it.";
    };

    allowedHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ config.networking.hostName ] ++ lib.attrNames net.reachedBy;
      defaultText = lib.literalExpression "this host, and every host that may reach it (matrix.machine.access in their host files)";
      description = ''
        Machines that may use it, by their name (hosts/<name>).

        Checked by the caller's tailnet address, which WireGuard has already
        authenticated. Anything else gets 403. The default follows the
        groups: a test phone, whose group reaches none of yours, never gets in.
      '';
    };

    extraAllowedAddresses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "127.0.0.1" ];
      description = "Addresses allowed besides allowedHosts.";
    };

    token = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Access key the app must send as well (Bearer), when not empty.

        The address check alone keeps it to your own machines; set this for
        a second lock, and type it into the app's settings. Private: set it
        in the host file from the vault.
      '';
    };

    stt = {
      model = lib.mkOption {
        type = lib.types.str;
        default = "medium";
        example = "large-v3-turbo";
        description = ''
          Whisper model that turns speech into text (faster-whisper name).

          medium understands Turkish well and runs on the CPU in a few
          seconds for a short request; small is quicker and makes more
          mistakes; large-v3-turbo is the most accurate and wants a GPU.
          Downloaded once, on first start.
        '';
      };
      device = lib.mkOption {
        type = lib.types.enum [ "cpu" "cuda" "auto" ];
        default = "cpu";
        description = ''
          Where Whisper runs.

          cpu by default: the GPU belongs to Ollama, and CUDA builds of
          CTranslate2 are not in the binary cache.
        '';
      };
      computeType = lib.mkOption {
        type = lib.types.str;
        default = "int8";
        description = "Number format for the model: int8 is fastest on a CPU, float16 on a GPU.";
      };
      cpuThreads = lib.mkOption {
        type = lib.types.int;
        default = 0;
        description = "CPU threads for Whisper; 0 lets it decide.";
      };
      languages = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "tr" "en" ];
        description = ''
          Languages that can be heard, the first being the default.

          Whisper guesses the language of each recording; a guess outside
          this list is replaced by the likeliest one inside it (a short
          Turkish sentence is sometimes taken for Azerbaijani).
        '';
      };
      beamSize = lib.mkOption {
        type = lib.types.int;
        default = 5;
        description = "Beam size: higher is a little more accurate and slower; 1 is fastest.";
      };
      prompt = lib.mkOption {
        type = lib.types.str;
        default = "Takvim, görevler, mailler, tool'lar, agent, Mjolnir, Logos, Nebuchadnezzar, Nextcloud, Matrix, WhatsApp, Signal, Tailscale.";
        description = ''
          Words to expect, so Whisper spells them right.

          Names of machines and apps it would otherwise hear as other words,
          and the English words said inside Turkish sentences (without them
          "hangi tool'lara erişimin" came out as "hangi tuğullara eşimli").
        '';
      };
    };

    tts = {
      voices = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { tr = "tr_TR-dfki-medium"; en = "en_US-lessac-medium"; };
        example = { tr = "tr_TR-fahrettin-medium"; en = "en_US-amy-medium"; };
        description = ''
          Piper voice for each language, by name.

          Known: tr_TR-dfki-medium, tr_TR-fahrettin-medium, tr_TR-fettah-medium,
          en_US-lessac-medium, en_US-amy-medium (rhasspy/piper-voices v1.0.0,
          pinned). The answer is spoken with the voice of the language that
          was heard.
        '';
      };
      maxSpokenChars = lib.mkOption {
        type = lib.types.int;
        default = 700;
        description = "Longest answer read aloud, in characters; the rest stays on the phone's screen.";
      };
      lengthScale = lib.mkOption {
        type = lib.types.nullOr lib.types.float;
        default = null;
        example = 0.9;
        description = "Speaking speed: below 1 is faster, above 1 slower. Null keeps the voice's own.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = unknownVoices == [ ];
        message = ''
          services.voice.tts.voices names ${lib.concatStringsSep ", " unknownVoices},
          which is not one of the pinned voices: ${lib.concatStringsSep ", " (lib.attrNames knownVoices)}.
        '';
      }
    ];

    users.users.matrix-voice = {
      isSystemUser = true;
      group = "matrix-voice";
      home = stateDir;
      description = "The voice service";
    };
    users.groups.matrix-voice = { };

    # Reachable over the tailnet only (tailscale0 is trusted anyway when the
    # tailnet-only firewall is on; this says so when it is not).
    networking.firewall.interfaces."tailscale0".allowedTCPPorts = [ cfg.port ];

    systemd.services."matrix-server-voice" = {
      description = "Voice service: speech to the agent and back";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" "tailscaled.service" "cliproxyapi.service" "matrix-server-agent-tools.service" ];
      wants = [ "network-online.target" ];
      path = [ pkgs.piper-tts pkgs.ffmpeg-headless ];
      environment = {
        HF_HOME = "${stateDir}/huggingface";
        HOME = stateDir;
      };
      # Binding the tailnet address fails until Tailscale is up; keep trying.
      startLimitIntervalSec = 0;
      serviceConfig = {
        User = "matrix-voice";
        Group = "matrix-voice";
        StateDirectory = "matrix-voice";
        StateDirectoryMode = "0750";
        WorkingDirectory = stateDir;
        SyslogIdentifier = "matrix-voice";
        ExecStart = "${python}/bin/python3 ${src}/voice_server.py --config ${voiceConfig}";
        # agent-tools' token, read by systemd as root: the file stays agent-tools' own.
        LoadCredential = lib.mkIf (config.services.agent.shellSocket == null) config.services.agent.loadCredential;
        Restart = "always";
        RestartSec = "15s";
        ProtectHome = true;
        ProtectSystem = "strict";
        PrivateTmp = true;
        NoNewPrivileges = true;
        ReadWritePaths = [ stateDir ];
      };
    };
  };
}
