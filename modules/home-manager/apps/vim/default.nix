# vim — Vim with clipboard shortcuts for selections and lines.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/vim ];
{ pkgs, ... }:
{
  home.packages = [ pkgs.vim ];

  # Leave the user's vimrc intact. Use the local clipboard binaries directly
  # so copying from an editor never forwards the text to other machines.
  home.file.".vim/plugin/clipboard.vim".text = ''
    if empty($SSH_CONNECTION)
      if !empty($WAYLAND_DISPLAY)
        let s:copy = '${pkgs.wl-clipboard}/bin/wl-copy'
      elseif !empty($DISPLAY)
        let s:copy = '${pkgs.xclip}/bin/xclip -selection clipboard -in >/dev/null 2>&1'
      endif
    endif
    ${builtins.readFile ./clipboard.vim}
  '';
}
