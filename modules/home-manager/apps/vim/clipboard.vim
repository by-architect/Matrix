" The terminal Vim package lacks the + register. Keep ordinary yanks local.
function! s:Copy() abort
  let text = getreg('"')
  if exists('s:copy')
    call system(s:copy, text)
    if !v:shell_error
      return
    endif
  endif

  " SSH and OpenShell can write the terminal clipboard through OSC 52.
  let encoded = system('base64 -w0', text)
  if v:shell_error
    echoerr 'Could not encode clipboard text'
    return
  endif
  let seq = "\e]52;c;" . encoded . "\x07"
  if !empty($TMUX)
    let seq = "\ePtmux;\e" . seq . "\e\\"
  endif
  call echoraw(seq)
endfunction

xnoremap "+y y<Cmd>call <SID>Copy()<CR>
nnoremap "+yy yy<Cmd>call <SID>Copy()<CR>
