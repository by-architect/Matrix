# download-picker-hook — the part of qutebrowser's config.py that asks where
# a download qutebrowser does itself is saved in the path picker
# (matrix/home/path-picker), instead of in its own prompt at the bottom.
#
# Returns Python text; default.nix adds it to config.py
# (programs.qutebrowser.extraConfig) when the path picker is on. How it works:
#   1. qutebrowser asks where to save a download with a question in its
#      status bar (downloads.location.prompt). Its question goes out through
#      message.global_bridge.ask; that is wrapped here, and a download's
#      question opens the path picker in save mode instead, with the
#      download's folder and file name filled in.
#   2. The file picked is the answer, as if it had been typed; Esc in the
#      picker cancels the download, as Esc in the prompt does. A picker that
#      does not start leaves the question to qutebrowser's prompt.
#   3. The downloads fct takes (downloads-hook.nix) never get here:
#      matrix-download asks in the path picker itself. These are the ones
#      qutebrowser keeps: from a tab that goes through a VPN, Tor or custom
#      DNS, a private window, while fct is off, and the rest
#      downloads-hook.nix lists.
#   4. QtWebEngine wants the answer before it goes on, so qutebrowser waits
#      for it, as it waits for its own prompt (pages keep working meanwhile).
# Written without the two sequences a Nix '' string treats specially, so
# nothing here is escaped.
#
# picker: matrix-path-picker's path (the portal's entry point:
# MULTIPLE DIRECTORY SAVE PATH OUT).
{ picker }:

''
# Matrix download picker (modules/home-manager/apps/qutebrowser/download-picker-hook.nix):
# where qutebrowser saves a download of its own is asked in the path picker.
def _matrix_download_picker():
    import os
    import sys
    import tempfile
    from qutebrowser.mainwindow import mainwindow
    from qutebrowser.misc import objects
    from qutebrowser.utils import log, message, usertypes, utils

    picker = "${picker}"
    running = set()   # the pickers open for questions that do not wait (:download)

    def suggestion(question):
        """The path the picker opens with: the folder qutebrowser suggests, and the file's name."""
        from qutebrowser.browser import downloads
        default = question.default if isinstance(question.default, str) else ""
        name = utils.sanitize_filename(getattr(question, "matrix_download_name", "") or "")
        if not default:
            default = downloads.download_dir()
        if default.endswith(os.sep) or os.path.isdir(default):
            return os.path.join(default, name) if name else os.path.join(default, "")
        return default

    def start(suggested, done):
        """Runs the path picker in save mode; done(path) when it closes (None: cancelled),
        done(False) when it did not start. The process, or None."""
        from qutebrowser.qt.core import QProcess
        folder = os.path.join(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}",
                              "matrix-download")
        try:
            os.makedirs(folder, mode=0o700, exist_ok=True)
            handle, out = tempfile.mkstemp(prefix="pick-", dir=folder)
            os.close(handle)
        except OSError:
            log.misc.exception("matrix download picker: no file for the picker's answer")
            done(False)
            return None
        proc = QProcess()
        ended = []

        def finish(started=True):
            if ended:
                return
            ended.append(True)
            chosen = None
            try:
                with open(out, encoding="utf-8") as f:
                    chosen = f.readline().rstrip("\n") or None
            except OSError:
                pass
            try:
                os.remove(out)
            except OSError:
                pass
            if not started:
                done(False)
                return
            ok = proc.exitStatus() == QProcess.ExitStatus.NormalExit and proc.exitCode() == 0
            done(chosen if ok else None)

        proc.finished.connect(lambda *_: finish())
        proc.errorOccurred.connect(
            lambda error: finish(False) if error == QProcess.ProcessError.FailedToStart else None)
        proc.start(picker, ["0", "0", "1", suggested, out])
        return proc

    def answer(question, path):
        """The picked file is the question's answer; None cancels the download."""
        try:
            if question.is_aborted:
                return
            if path is None:
                question.cancel()
            else:
                from qutebrowser.browser import downloads
                question.answer = downloads.FileDownloadTarget(path)
                question.done()
        except RuntimeError:
            pass   # the question is gone: the download was cancelled meanwhile

    def install():
        """Wraps qutebrowser's download questions (once its download code is loaded)."""
        if getattr(objects, "matrix_download_picker", False):   # not again on :config-source
            return
        from qutebrowser.browser import downloads

        original_init = downloads.AbstractDownloadManager._init_filename_question

        def init_filename_question(self, question, download):
            # The file's name, for the picker (the question has only the folder,
            # with downloads.location.suggestion = path).
            question.matrix_download_name = getattr(download, "basename", "") or ""
            return original_init(self, question, download)

        downloads.AbstractDownloadManager._init_filename_question = init_filename_question

        original_ask = message.GlobalMessageBridge.ask

        def ask(self, question, blocking, *, log_stack=False):
            if question.mode != usertypes.PromptMode.download or not os.access(picker, os.X_OK):
                return original_ask(self, question, blocking, log_stack=log_stack)
            suggested = suggestion(question)
            if blocking:
                from qutebrowser.qt.core import QEventLoop
                loop = QEventLoop()
                result = []

                def done(path):
                    result.append(path)
                    loop.quit()

                proc = start(suggested, done)
                if not result:
                    loop.exec()
                del proc
                if result[0] is False:
                    message.error("The path picker did not start: say where to save it here")
                    return original_ask(self, question, blocking, log_stack=log_stack)
                answer(question, result[0])
                return None

            state = {"proc": None, "ended": False}

            def later(path):
                state["ended"] = True
                running.discard(state["proc"])
                if path is False:
                    message.error("The path picker did not start: say where to save it here")
                    original_ask(self, question, False, log_stack=log_stack)
                else:
                    answer(question, path)

            state["proc"] = start(suggested, later)
            if state["proc"] is not None and not state["ended"]:
                running.add(state["proc"])   # kept until it closes
            return None

        message.GlobalMessageBridge.ask = ask
        objects.matrix_download_picker = True

    # qutebrowser drops what config.py imports once it has run, so its download
    # code is wrapped when the first window is made (or at once, on :config-source).
    if "qutebrowser.browser.downloads" in sys.modules:
        install()
    elif not getattr(objects, "matrix_download_picker_waiting", False):
        original_window_init = mainwindow.MainWindow.__init__

        def window_init(self, *args, **kwargs):
            install()
            original_window_init(self, *args, **kwargs)

        mainwindow.MainWindow.__init__ = window_init
        objects.matrix_download_picker_waiting = True


_matrix_download_picker()
''
