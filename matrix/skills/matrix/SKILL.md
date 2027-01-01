---
name: matrix
description: Work on the Matrix Nix configuration repository. Use when adding, fixing or reviewing its modules, host settings, templates, Vaultwarden integration, project shells or commands such as matrix, pm and pmc.
---

# Working on Matrix

If a verified fix or a user correction reveals a gap in this skill, improve the attached `SKILL.md` with the smallest reusable change. Leave out private details and one-off workarounds. Mention any change in your summary.

## Keep modules portable

- Put one-time migrations and other one-off tasks in standalone scripts run explicitly from the checkout. Keep them out of Nix configurations, installed commands, build and update workers, and activation hooks. Document how to run the script and how to resume after interruption.
- A `null` module option can inherit a value from `main/host`, including lists from `config-services.settings`. Test migration with nonempty sample lists, explicit empty overrides and an already migrated note. Check both the editor and the Nix result after an edit.
- When testing `matrix config`, cover both a sparse saved module and a new one. Read the editor preview as JSONC. Its default hints describe declarations, so verify inherited values through Nix and check that the hints stay out of saved settings.
- To repair one inherited list on an already migrated host, use `scripts/migrate-hosts.py HOST --module MODULE`. Validate the changed options independently of stale settings in other modules. Report the failing field path and keep private Nix diagnostics out of logs.
- For standalone validators using `--store dummy://`, resolve `nixpkgs=flake:nixpkgs` with the normal store first. Pass the resolved directory in `NIX_PATH` and test the script entry point with a local flake registry. The dummy store cannot fetch the flake.
- Keep hibernation settings inside the target machine's `/etc/nixos/hardware-configuration.nix` and disko layouts in `/etc/nixos/disk.nix`. Back up the hardware file before regenerating it. Keep reusable hardware modules selectable in `matrix config`.
- Start with the nearest `TEMPLATE.nix` and a similar module. Put reusable server, system, Home Manager and Android modules under `modules/`. Keep Matrix-specific integration in `matrix/system`, `matrix/home` and `matrix/helpers`.
- Make one import work from another repository. Import required modules directly and reuse helpers as needed. Guard optional integrations and document any required inputs. Avoid assumptions about Matrix's flake, host list, checkout location or private vault.
- In Matrix, importing a module turns it on. Avoid a second top-level enable switch. Keep the header's `Use it:` import example accurate so the template generator can find the module.
- Give each module a small set of clearly named, typed options under its own namespace. Reuse existing NixOS or Home Manager options. Give each setting a short, plain first sentence and a safe default when possible.
- Keep machine choices in the host configuration. Use `matrix config <host> main/matrix` for shared settings, the module editor for options and `main/host` for computed Nix. The checkout has no `hosts/` directory. Use `templates/TEMPLATE.nix` as a reference. Test with sample vault notes from `tests/sample_vault.py` and keep legacy migration inputs under `tests/legacy/`. Use the host's Home Manager imports for user apps and derive paths from Home Manager or the configured projects root.
- Get active hosts from `matrix/helpers/machines.nix` and permitted peers from `network-helper.nix`. A host with top-level `enabled: false` stays editable. Test that a checkout file cannot restore it to monitor or build targets. Resolve `host.adbKey-vault` only from the key item's `pub` field.

## Keep files reproducible and private

- Prefer Nix for scripts, executables and generated files. Use `pkgs.writeShellApplication` with explicit `runtimeInputs`, `pkgs.writeText` or Home Manager file options. Package existing source through Nix. Never copy a live application profile into the tree.
- For Matrix commands, use `mkApp` from `matrix/helpers/printer-helper.nix`. Update the command's help and the matching README example together.
- For server containers, pin the image version, use the `matrix-server-<app>` name and keep persistent data under a configurable path. Use `lib.mkMerge` when combining overlapping service settings.
- Store private data in Vaultwarden. Resolve it at the host boundary with `matrix/helpers/vault.nix` and the existing `nx-vault` workflow. Prefer a runtime secret file when available. Keep private values out of Git, the Nix store, logs, examples, tests and commit drafts. Use fictional values such as `example.invalid` in examples.
- Name new vault references `<purpose>-<type>-vault`, for example `proton-key-vault`. Use `token-vault` or `password-vault` when the enclosing setting supplies the purpose. For a service that opens a vault item at runtime, declare the full suffixed option and test that only its canonical item name reaches the generated command.
- For Proton VPN, check `ready` and `profileError` before debugging routes. A WireGuard key pair needs a server endpoint. A full Proton download can go in the note's hidden `config` field. Test with disposable keys and `bash tests/proton-network-test.sh` in a user-requested guest.

## Diagnose Android with the system-helper skill

Read `/sandbox/skills/system-helper/SKILL.md` for phone checks. In the config shell use `system-helper hosts` and `system-helper --help` to check availability. For an allowed phone such as Logos, compare `matrix build logos --log` on the builder with `system-helper --host logos nixup generation` and `system-helper --host logos nixup apply`. A dropped SSH session can leave a completed generation.

- Check `system-helper --host logos nixup log tailnet-routes` for the first error before a restart loop. Use `ip link show tailnet0` and `ip -4 route show table 5255` with the same helper prefix. Inbound SSH can work while outbound app routing fails.
- For MPD or Syncthing, use `system-helper --host logos nixup log mpd`, `system-helper --host logos ss -lnt`, `system-helper --host logos sm list-volumes all` and `system-helper --host logos dmesg storage`. Compare the volume state with `RequiresMountsFor` before changing a path. Preserve unmountable media.
- SSH is the default. For an existing authorized ADB connection, use `system-helper --host logos adb devices`, then `system-helper --host logos adb nixup log mpd`. USB needs the phone's `adbSerial` in its host note. The helper handles fixed `su -c` reads. Never run raw SSH, ADB or sudo in the config shell.
- In the user's own terminal only, equivalent examples are `ssh-logos 'su -c "sm list-volumes all"'`, `adb -s SERIAL shell 'su -c "sm list-volumes all"'` and, for Linux kernel errors, `sudo -n journalctl --no-pager -b -k -n 100`. See the system-helper skill for the full commands. Remove private values from reports.
- Test new checks through the host socket dispatcher with `pmc limited python3 -I -B tests/test_system_helper.py`. Verify the fixed commands, rejected inputs and destination restrictions for both transports.

## Finish each change

1. For every feature, add a minimal example and a short explanation to the relevant template. Keep hand-written examples outside generated sections. For generated host examples, update the source in `scripts/template/`. Run `pmc limited scripts/gen-template.sh` when the local vault and Nix inputs are available. Check the public output for private data.
2. Check the module with only its declared dependencies and test the affected host settings. Run builds and tests through `pmc`, including `pmc limited` for Nix evaluations. Leave memory and swap settings alone. Report any checks you could not run.
3. Keep repeatable project commands in the project's `scripts/` beside `branches/`. Follow `Common/docs/project-scripts.md` and its templates. Keep build output in `builds/`.
4. Follow `matrix/home/project-manager/agent-workflow.md`. Only handle issues named by the user. Without one, skip the tracker and use an unnumbered title. Update the root `Commit.md` with one entry per planned commit and exact paths. Check preview support with `pm c -h` first. Leave Git writes to the user.
5. Report changes and checks in short, plain bullets. End with `User Todo` only when the user has steps left to perform.
