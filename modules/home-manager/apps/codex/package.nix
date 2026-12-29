# Use the same executable for Home Manager, OpenShell and T3. OpenShell
# checks the real bin/codex path before handing a request to its provider.
# Matrix pins nixpkgs-unstable's 0.180.0. Run tests.vim when updating the
# pin and drop the patch when upstream provides visual prompt editing.
{ codex }:

let
  visual = codex.overrideAttrs (old: {
    patches = old.patches ++ [ ./vim-visual.patch ];
    postPatch = old.postPatch + ''
      cp ${./vim_visual.rs} tui/src/bottom_pane/textarea/vim_visual.rs
    '';
    passthru = old.passthru // {
      newestModel = "gpt-6.3-astra";
      tests = old.passthru.tests // {
        vim = visual.overrideAttrs (base: {
          name = "codex-vim-test-${base.version}";
          buildPhase = ''
            composer=tui/src/bottom_pane/chat_composer
            cp ${./claude-defaults.toml} "$composer/claude-defaults.toml"
            cat ${./vim_visual_tests.rs} >> "$composer/vim_register_tests.rs"
            export CARGO_PROFILE_TEST_DEBUG=0
            # The upstream remapping tests bind and unbind v for other commands.
            cargo test --offline -j "$NIX_BUILD_CORES" -p codex-tui --lib -- \
              vim_visual paste_before_and_uppercase_aliases_support_remapping_and_unbinding \
              undo_and_redo_use_configured_bindings_and_support_unbinding
          '';
          installPhase = "touch $out";
          postInstall = "";
          doInstallCheck = false;
        });
      };
    };
  });
in visual
