# cli-penetration — security testing tools: the whole RedNix toolkit (~700 tools), from nixpkgs-unstable.
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/cli-penetration.nix ];
#
# The list and its groups follow RedNix's packages.nix (github.com/redcode-labs/RedNix).
# Left out: pwndbg and nix-alien (not in nixpkgs, RedNix takes them from their own flakes),
# checkov and tunnelgraf (need insecure ecdsa/paramiko allowed) and nrfutil (needs the
# SEGGER J-Link licence accepted). Also left out, because nixpkgs-unstable marks a library
# they need as broken: whispers, swaggerhole and mobsf (semgrep, broken by mcp 2),
# mitmproxy2swagger (the mitmproxy library, broken by aioquic 1.3), safety-cli (broken
# by typer 0.27) and pacu (its awscli 1.x needs an older botocore than nixpkgs has). Tools another profile already installs (curl, gdb, tmux, …)
# are left out too, so the two copies do not clash.
#
# Many of these tools ship the same file names, so, as RedNix does, they go into one bundle
# that ignores clashes; it is low priority, so any other profile's file wins over its own.
#
# When the flake inputs (home-manager.extraSpecialArgs) include penetration-tools, the tools
# come from that older nixos-unstable snapshot, which still builds all of them (see flake.nix).
{ config, pkgs, pkgs-unstable, lib, ... }@args:
let
  pkgs-tools =
    if args ? inputs && args.inputs ? penetration-tools then
      import args.inputs.penetration-tools {
        inherit (pkgs.stdenv.hostPlatform) system;
        config.allowUnfree = true;
      }
    else
      pkgs-unstable;

  # ghost: nixpkgs-unstable no longer builds it as it is: its library
  # pex-entysec fails the new Python metadata check (the package is named
  # "pex-entysec", the project inside it "pex"). Drop this once nixpkgs
  # fixes it.
  ghost = pkgs-tools.ghost.overridePythonAttrs (old: {
    dependencies = map
      (d: if (d.pname or "") == "pex-entysec"
        then d.overridePythonAttrs { dontCheckPythonMetadata = true; }
        else d)
      old.dependencies;
  });

  # legba: nixpkgs still has 0.11.0, whose sqlx 0.7 does not compile with
  # Rust 1.100 or later (the never type change). Upstream's 1.x releases
  # use sqlx 0.8; nixpkgs missed them because their tags dropped the "v".
  # Use nixpkgs' OpenSSL instead of building one from source. Drop this
  # once nixpkgs has 1.3.0 or later.
  legba = pkgs-tools.legba.overrideAttrs (finalAttrs: old: {
    version = "1.3.0";
    src = pkgs-tools.fetchFromGitHub {
      owner = "evilsocket";
      repo = "legba";
      tag = finalAttrs.version;
      hash = "sha256-FrmPR9K/Ci+fm0IzmczgfRHVa1tYYNuaNnlfO9bQwDU=";
    };
    cargoHash = "sha256-G/O8no8yIYqpAhEA6r7qYckpTQb/PtV0U+Ysl5R/f9k=";
    env = old.env // { OPENSSL_NO_VENDOR = true; };
  });
in
{


  config = {
    home.shellAliases = {
        pen-nmap = "sudo nmap -p- -n -Pn -T4 --max-retries 1 --min-rate 1000";
    };
    home.packages = [
      # Priority 100: below everything else, nixpkgs' own low-priority packages (10) included.
      (lib.setPrio 100 (pkgs-tools.buildEnv {
        name = "penetration-tools";
        ignoreCollisions = true;
        paths = with pkgs-tools; [
          # ── RCL ─────────────────────────────────────────────────────────
          sammler
          gosh
          godspeed
          snowcrash

          # ── archive-tools ───────────────────────────────────────────────
          cabextract
          unrar

          # ── bluetooth ───────────────────────────────────────────────────
          python3Packages.bleak
          bluewalker
          redfang
          ubertooth

          # ── ci ──────────────────────────────────────────────────────────
          oshka
          trajan

          # ── containers ──────────────────────────────────────────────────
          cdk-go
          clair
          cliam
          cloudlist
          copacetic
          dive
          dockle
          grype
          trivy
          fwanalyzer
          varunastra

          # ── crypto ──────────────────────────────────────────────────────
          (sage.override {
            requireSageTests = false;
            extraPythonPackages = p: with p; [ pwntools pycryptodome gmpy2 ];
          })

          # ── dns ─────────────────────────────────────────────────────────
          aiodnsbrute
          amass
          bind
          dnsenum
          dnsmonster
          dnsrecon
          dnstake
          dnstracer
          dnstwist
          dnspeep
          dnsx
          dnsvalidator
          domain-check
          fierce
          findomain
          knockpy
          massdns
          mhost
          puredns
          subcat
          subfinder
          subprober
          subzerod
          tldfinder
          tldx
          wtfis

          # ── exploits ────────────────────────────────────────────────────
          exploitdb
          go-exploitdb
          keedump
          padre
          sploitscan
          lmp
          logmap

          # ── forensics ───────────────────────────────────────────────────
          afflib
          amoco
          chainsaw
          dcfldd
          ddrescue
          ddrescueview
          dislocker
          dismember
          python3Packages.distorm3
          exiv2
          ext4magic
          extundelete
          foremost
          gzrt
          hayabusa-sec
          hivex
          hstsparser
          malwoverview
          noseyparker
          nwipe
          recoverjpeg
          safecopy
          sleuthkit
          srm
          stegseek
          stegsolve
          testdisk
          unblob
          wipe
          xorex
          capstone
          pdf-parser

          # ── fuzzers ─────────────────────────────────────────────────────
          aflplusplus
          feroxbuster
          ffuf
          honggfuzz
          radamsa
          regexploit
          scout
          ssdeep
          wfuzz
          zzuf

          # ── general ─────────────────────────────────────────────────────
          bat
          btop
          certinfo-go
          chrony
          cyberchef
          dorkscout
          easyeasm
          exiflooter
          firefox-bin
          flashrom
          girsh
          grex
          gtfocli
          htop
          http-server
          httpie
          hurl
          i2pd
          iftop
          inetutils
          inxi
          iotop
          iproute2
          iw
          killall
          lynx
          macchanger
          nano
          ngrok
          parted
          procs
          pspy
          pwgen
          ranger
          ripgrep-all
          ronin
          sd
          shellz
          spyre
          tor
          torsocks
          xh

          # ── git ─────────────────────────────────────────────────────────
          betterleaks
          bomber-go
          cargo-audit
          corrode-scanner
          credential-detector
          detect-secrets
          errcheck
          freeze
          garble
          gitjacker
          gitleaks
          gitls
          git-secret
          gitxray
          gokart
          hexora
          kingfisher
          legitify
          osv-detector
          packj
          pip-audit
          secrethound
          secretscanner
          skjold
          tell-me-your-secrets
          trufflehog
          xeol
          zentra

          # ── hardware ────────────────────────────────────────────────────
          arduino
          cantoolz
          cmospwd
          embedxpl
          esptool
          extrude
          gallia
          hachoir
          mithril
          moria
          packetry
          teensy-loader-cli
          termineter
          tytools
          python3Packages.python-can
          python3Packages.pyi2cflash
          python3Packages.pyspiflash

          # ── ids ─────────────────────────────────────────────────────────
          teler
          waf-tester
          wafw00f

          # ── info-gathering ──────────────────────────────────────────────
          cloudbrute
          enumerepo
          exposor
          holehe
          lse
          maigret
          metabigor
          ntopng
          raccoon-scanner
          recon-ng
          sherlock
          sn0int
          socialscan
          theharvester
          urlhunter
          xnldorker

          # ── cloud ───────────────────────────────────────────────────────
          agneyastra
          cloud-nuke
          cloudfox
          ec2stepshell
          gato
          gcp-scanner
          goblob
          grimoire
          imdshift
          poutine
          prowler
          yatas

          # ── kubernetes ──────────────────────────────────────────────────
          cfripper
          cirrusgo
          kdigger
          kube-hunter
          kube-score
          kubeaudit
          kubestroyer
          kubescape
          peirates
          popeye

          # ── ldap ────────────────────────────────────────────────────────
          adenum
          hekatomb
          msldapdump
          ldapmonitor
          ldapdomaindump
          ldapnomnom
          ldeep
          silenthound

          # ── load-testing ────────────────────────────────────────────────
          ali
          drill
          cassowary
          ddosify
          oha
          siege
          tsung
          vegeta

          # ── misc ────────────────────────────────────────────────────────
          ares-rs
          badchars
          changetower
          creds
          doona
          galleta
          honeytrap
          jwt-cli
          kepler
          nali
          nmap-formatter
          penelope
          python3Packages.pytenable
          snscrape
          sr2t
          sttr
          troubadix

          # ── mobile ──────────────────────────────────────────────────────
          abootimg
          androguard
          apkeep
          apkleaks
          apktool
          dex2jar
          ghost
          morf
          otadump
          payload-dumper-go
          simg2img
          trueseeing

          # ── network ─────────────────────────────────────────────────────
          redis
          mysql-shell
          arping
          atftp
          arpoison
          bandwhich
          cdncheck
          evillimiter
          ipcalc
          iperf2
          iputils
          jwhois
          lftp
          mdns-scanner
          mitm6
          mtr
          ncftp
          netcat-gnu
          netdiscover
          netkittftp
          netmask
          nfswolf
          nload
          nuttcp
          nxc-rs
          p0f
          pingu
          putty
          pwnat
          rdap
          responder
          route-graph
          rustcat
          sshping
          sslh
          tcping-rs
          tcptraceroute
          wbox
          whois
          whosthere
          yersinia

          # ── packet-generators ───────────────────────────────────────────
          boofuzz
          gping
          fping
          hping
          ostinato
          python3Packages.scapy

          # ── passwords ───────────────────────────────────────────────────
          authoscope
          brutecraber
          bruteforce-luks
          brutespray
          cewl
          chntpw
          ciphey
          conpass
          crack-hash
          crowbar
          crunch
          h8mail
          hashcat
          hashcat-utils
          hashdeep
          hcxtools
          john
          legba
          medusa
          nasty
          ncrack
          nth
          phrasendrescher
          spearspray
          spraycharles
          thc-hydra
          truecrack

          # ── port-scanners ───────────────────────────────────────────────
          arp-scan-rs
          asphyxia
          das
          havn
          ipscan
          lazynmap
          masscan
          naabu
          netscan
          nmap
          portwave
          rustscan
          smap
          sx-go
          udpx
          zmap

          # ── protocols ───────────────────────────────────────────────────
          freerdp
          mosh
          net-snmp
          nfs-utils
          ntp
          openvpn
          samba
          step-cli
          tigervnc
          wireguard-go
          wireguard-tools
          wtcat
          xrdp

          # ── reporting ───────────────────────────────────────────────────
          cherrytree
          dos2unix

          # ── reverse-engineering ─────────────────────────────────────────
          bingrep
          bytecode-viewer
          capa
          cutter
          flare-floss
          gef
          ghidra-bin
          hacksguard
          hfinger
          imhex
          ioc-scan
          mono
          pev
          python3Packages.karton-core
          python3Packages.malduck
          python3Packages.r2pipe
          radare2
          reknife
          rizin
          stacks
          unicorn
          volatility3
          xortool
          yara
          yara-x
          zkar
          zydis

          # ── services ────────────────────────────────────────────────────
          acltoolkit
          checkip
          ghunt
          ike-scan
          ikebuster
          keepwn
          metasploit
          mqattack
          nbutools
          nerva
          nuclei
          nuclei-templates
          openrisk
          osv-scanner
          traitor
          uncover

          # ── email ───────────────────────────────────────────────────────
          mx-takeover
          ruler
          smtpeek
          swaks
          trustymail

          # ── smartcards ──────────────────────────────────────────────────
          cardpeek
          libfreefare
          mfcuk
          mfoc
          python3Packages.emv

          # ── snmp ────────────────────────────────────────────────────────
          braa
          onesixtyone
          snmpcheck
          snmpen

          # ── sql ─────────────────────────────────────────────────────────
          freetds
          ghauri
          laudanum
          mongoaudit
          nosqli
          pysqlrecon
          sqlcmd
          sqlmap
          sqlmc
          unixodbcDrivers.msodbcsql18

          # ── ssh ─────────────────────────────────────────────────────────
          baboossh
          sshchecker
          ssh-audit
          ssh-mitm

          # ── ssl-tls ─────────────────────────────────────────────────────
          cero
          cryptoscan
          gsan
          mini-pqc
          pqc-bench
          pqcscan
          sslscan
          ssldump
          sslsplit
          sslstrip
          testssl
          tlsinfo
          tlsx

          # ── supply-chain ────────────────────────────────────────────────
          chain-bench
          qbom
          sh4d0wup
          witness

          # ── terminals ───────────────────────────────────────────────────
          cutecom
          minicom
          picocom
          socat
          screen
          zellij

          # ── terraform ───────────────────────────────────────────────────
          terrascan
          tfsec

          # ── traffic ─────────────────────────────────────────────────────
          above
          dhcpdump
          dnstop
          driftnet
          fluere
          goreplay
          httpdump
          joincap
          junkie
          netsniff-ng
          ngrep
          secrets-extractor
          sniffglue
          tcpdump
          tcpflow
          tcpreplay
          termshark
          python3Packages.pyshark
          wireshark
          wireshark-cli
          zeek

          # ── tunnels ─────────────────────────────────────────────────────
          bore-cli
          chisel
          corkscrew
          hans
          httptunnel
          iodine
          sish
          sshuttle
          stunnel
          udptunnel
          wstunnel

          # ── voip ────────────────────────────────────────────────────────
          sipp
          sipsak
          sipvicious
          sngrep

          # ── vuln-analysis ───────────────────────────────────────────────
          cert-x-gen
          checksec
          cve-prioritizer
          flawz
          linux-exploit-suggester
          lynis
          search-vulns
          stave
          tracee
          vulnix
          vuls

          # ── web ─────────────────────────────────────────────────────────
          albedo
          arjun
          atac
          bettercap
          brakeman
          burpsuite
          cameradar
          cansina
          cariddi
          cf-hero
          chopchop
          cogitator
          commix
          corsair
          crackql
          crlfsuite
          dalfox
          davtest
          dirstalk
          dirb
          dirbuster
          dismap
          ettercap
          forbidden
          galer
          gau
          genzai
          gobuster
          gospider
          gotestwaf
          gowitness
          graphpython
          graphqlmaker
          graphqlmap
          graphw00f
          h2spec
          hakrawler
          hey
          httpx
          python3Packages.hakuin
          hyperpotamus
          introspectre
          jaeles
          jsubfinder
          jwt-hack
          katana
          kiterunner
          mantra
          mitmproxy
          monsoon
          mubeng
          nikto
          nomore403
          ntlmrecon
          offat
          photon
          plecost
          proxify
          proxychains
          redsocks
          rshijack
          scraper
          slowlorust
          snallygaster
          subjs
          terminus-rs
          uddup
          urlfinder
          urx
          wad
          wappalyzergo
          webanalyze
          websecprobe
          whatweb
          wprecon
          wpscan
          wsrepl
          wuzz
          xcrawl3r
          xnlinkfinder
          xssearch
          xsstrike
          xsubfind3r
          zap

          # ── windows ─────────────────────────────────────────────────────
          adidnsdump
          adreaper
          autobloody
          azurehound
          bloodhound-ce
          bloodhound-py
          certi
          certipy
          certsync
          coercer
          credwolf
          donpapi
          enum4linux
          enum4linux-ng
          erosmb
          evil-winrm
          evil-winrm-py
          ghosthound
          go365
          gomapenum
          kerbrute
          kerbwolf
          knowsmore
          lil-pwny
          nbtscan
          nbtscanner
          ntdswolf
          offensive-azure
          powerview
          pre2k
          python3Packages.lsassy
          python3Packages.pypykatz
          pywhisker
          rdwatool
          sccmhunter
          sharefinder
          skewrun
          smbmap
          smbscan
          taskhound

          # ── wireless ────────────────────────────────────────────────────
          aircrack-ng
          airgeddon
          airgorah
          bully
          cowpatty
          dbmonster
          gqrx
          hcxdumptool
          horst
          kalibrate-hackrf
          kalibrate-rtl
          killerbee
          kismet
          multimon-ng
          netscanner
          pixiewps
          reaverwps
          reaverwps-t6x
          sniffcrack
          wavemon
          wepwolf
          wifite2
          wpawolf
          zigpy-cli
        ];
      }))
    ];
  };
}
