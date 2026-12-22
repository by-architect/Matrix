# runner-data — the commands in qutebrowser's runner (Alt+Enter), as data.
#
# Each one is { name; command; }: `name` is the line the runner lists, and
# `command` is what it runs in qutebrowser, written as on its command line
# (;; between several; {url}, {title} and the like are filled in). A host
# adds its own with programs.qutebrowser.runnerCommands.
[
  # Dark Reader (darkreader.nix), for the site in the current tab; the site
  # keeps the choice.
  { name = "Dark Reader on for this site"; command = "jseval --quiet --world user darkReaderOn()"; }
  { name = "Dark Reader off for this site"; command = "jseval --quiet --world user darkReaderOff()"; }

  # Logins and passkeys from the vault the builds read, with nx-vault's login
  # (bitwarden-script.nix). The ones that ask which login show the current
  # site's first; what is saved goes into the vault (nx-vault login).
  { name = "Fill with Bitwarden"; command = "spawn --userscript matrix-bitwarden login"; }
  { name = "Fill username with Bitwarden"; command = "spawn --userscript matrix-bitwarden username"; }
  { name = "Fill password with Bitwarden"; command = "spawn --userscript matrix-bitwarden password"; }
  { name = "Fill one-time code with Bitwarden"; command = "spawn --userscript matrix-bitwarden code"; }
  # A payment card form: the card's number, name, expiry and security code
  # (a form in another site's payment frame: click in its number field first).
  { name = "Fill card with Bitwarden"; command = "spawn --userscript matrix-bitwarden card"; }
  # Answers the page's passkey request (passkey-shim.nix): signs in, or saves a new one.
  { name = "Passkey: sign in, or save a new one"; command = "spawn --userscript matrix-bitwarden passkey"; }
  { name = "Save this login to Bitwarden"; command = "spawn --userscript matrix-bitwarden save"; }
  { name = "Create a login for this site"; command = "spawn --userscript matrix-bitwarden create"; }
  { name = "New password for this site"; command = "spawn --userscript matrix-bitwarden new-password"; }
  { name = "New username"; command = "spawn --userscript matrix-bitwarden new-username"; }
  { name = "Set up an authenticator code for this site"; command = "spawn --userscript matrix-bitwarden authenticator"; }
  { name = "Sync Bitwarden"; command = "spawn --userscript matrix-bitwarden sync"; }

  # A new private Duck Address (duck-script.nix), copied, and typed into the
  # focused field if there is one.
  { name = "New Duck Address"; command = "spawn --userscript qute-duck runner"; }

  # Adblock (adblock.nix, adblock-script.nix): qutebrowser's own blocker,
  # everywhere or for the site in the current tab; the choices are kept.
  { name = "Adblock on"; command = "spawn --userscript matrix-adblock on"; }
  { name = "Adblock off"; command = "spawn --userscript matrix-adblock off"; }
  { name = "Adblock on for this site"; command = "spawn --userscript matrix-adblock site-on"; }
  { name = "Adblock off for this site"; command = "spawn --userscript matrix-adblock site-off"; }
  { name = "Adblock status"; command = "spawn --userscript matrix-adblock status"; }
  { name = "Update the adblock lists"; command = "adblock-update"; }

  # A new one is one more line like these, for example:
  # { name = "Open this page in mpv"; command = "spawn --detach mpv {url}"; }
]
