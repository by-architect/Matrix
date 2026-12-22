# darkreader — Dark Reader as a qutebrowser user script.
#
# qutebrowser cannot run browser extensions, but Dark Reader also ships as a
# plain JavaScript library (the npm package). This wraps that library in a
# greasemonkey script that turns it on for every web page, with the shared
# theme's background, text and selection colors.
#
# It runs in qutebrowser's "user" JavaScript world: it sees the page but the
# page's own scripts cannot see or break it. darkReaderToggle(), called from
# the Alt+d bind (keyBindings in default.nix), turns it off or on for the current site,
# and darkReaderOn() / darkReaderOff() (the runner's "Dark Reader on/off for
# this site", runner-data.nix) set it; the choice is kept in that site's
# localStorage.
#
# Dark Reader also needs a helper inside the page's own world: it tells Dark
# Reader when the page changes its styles in ways the page's elements do not
# show (styles added from code, the styles of web components). Dark Reader
# puts it in as an inline <script>, which pages with a strict Content Security
# Policy or Trusted Types (Reddit, YouTube, GitHub, most Google sites) refuse:
# there their web components stayed light (Reddit's search box and buttons),
# and on YouTube the refusal stopped Dark Reader halfway. So the helper comes
# as a second user script, darkreader-proxy.user.js, in the page's world,
# which qutebrowser adds whatever the page allows; Dark Reader hands it its
# settings with a page event instead (proxyHandshake below). The result is a
# folder with both scripts.
#
# Dark Reader works out a color built from variables once for the whole page,
# and drops the variable that sets how see-through it is: Tailwind's
# rgb(0 0 0 / var(--tw-bg-opacity, 1)) came out solid. Vaultwarden keeps such
# a black layer invisible over its whole vault, which then showed nothing but
# black. The library is patched to keep that part as the page wrote it
# (keepAlpha below; tests/qutebrowser-darkreader-test.sh checks it).
{ lib, pkgs }:

let
  # Its colors (dark).
  ui = {
    bg = "#232324";
    fg = "#c6c6c6";
    selectionBg = "#4a4d56";
  };

  version = "4.9.135";
  src = pkgs.fetchurl {
    url = "https://registry.npmjs.org/darkreader/-/darkreader-${version}.tgz";
    hash = "sha512-h/gmS/KzY8HgmsgOSFh7ssJnsC5ymuhIwZqxksPKCS1K400OUJyjDPZN1L2YIrzX+oezhVUNnCDZPfmPUvdJNA==";
  };

  options = builtins.toJSON {
    darkSchemeBackgroundColor = ui.bg;
    darkSchemeTextColor = ui.fg;
    selectionColor = ui.selectionBg;
  };

  header = pkgs.writeText "darkreader-header.js" ''
    // ==UserScript==
    // @name         Dark Reader
    // @version      ${version}
    // @description  Dark mode for every page (Dark Reader ${version}, MIT)
    // @match        *://*/*
    // @match        file:///*
    // @run-at       document-start
    // @qute-js-world user
    // ==/UserScript==
  '';

  # Called from the two places in the library that work out a color built
  # from variables (patched in below). That color keeps the page's own
  # see-through part when the page sets it with a variable, as Tailwind's
  # rgb(0 0 0 / var(--tw-bg-opacity, 1)) or Bootstrap's
  # rgba(var(--bs-dark-rgb), var(--bs-bg-opacity)): each element then gets
  # its own again, where Dark Reader had picked one for all of them.
  keepAlpha = pkgs.writeText "darkreader-keep-alpha.js" ''
    function matrixDarkReaderKeepAlpha(source, modified) {
      if (typeof source !== "string" || typeof modified !== "string") return modified;
      const text = source.trim();
      if (!/^(rgb|hsl)a?\(/i.test(text)) return modified;
      const commas = [];
      let depth = 0;
      let slash = -1;
      let end = -1;
      for (let i = text.indexOf("(") + 1; i < text.length && end < 0; i++) {
        const ch = text[i];
        if (ch === "(") depth++;
        else if (ch === ")") {
          if (depth === 0) end = i;
          else depth--;
        } else if (depth === 0 && ch === "/") slash = i;
        else if (depth === 0 && ch === ",") commas.push(i);
      }
      // One color only: its closing bracket ends the value.
      if (end !== text.length - 1) return modified;
      // The see-through part: after the "/", or the last of two or four
      // parts (rgba(var(--rgb), var(--a)), rgba(r, g, b, a)); three parts
      // are red, green and blue.
      let alpha = "";
      if (slash >= 0) alpha = text.slice(slash + 1, end);
      else if (commas.length === 1 || commas.length === 3) alpha = text.slice(commas[commas.length - 1] + 1, end);
      alpha = alpha.trim();
      if (!alpha.includes("var(")) return modified;
      return "rgb(from " + modified + " r g b / " + alpha + ")";
    }
  '';

  # Dark Reader's side of the helper (darkreader-proxy.user.js): called where
  # the library puts its inline <script> (patched in below), it sends the
  # settings that script would have had, and hands back an inert element for
  # the library to insert and remove instead. Both scripts start with the
  # page, either one first: the helper asks when it is ready, and gets the
  # settings again while Dark Reader is on.
  proxyHandshake = pkgs.writeText "darkreader-proxy-handshake.js" ''
    let matrixDarkReaderProxySettings = null;
    function matrixDarkReaderProxy(styleSheets, customElements) {
      matrixDarkReaderProxySettings = styleSheets + "," + customElements;
      document.dispatchEvent(new CustomEvent("__matrix_darkreader__proxy", { detail: matrixDarkReaderProxySettings }));
      return document.createElement("template");
    }
    document.addEventListener("__matrix_darkreader__proxyReady", () => {
      if (matrixDarkReaderProxySettings && DarkReader.isEnabled()) {
        document.dispatchEvent(new CustomEvent("__matrix_darkreader__proxy", { detail: matrixDarkReaderProxySettings }));
      }
    });
  '';

  proxyHeader = pkgs.writeText "darkreader-proxy-header.js" ''
    // ==UserScript==
    // @name         Dark Reader page helper
    // @version      ${version}
    // @description  Dark Reader's helper in the page's own world (Dark Reader ${version}, MIT)
    // @match        *://*/*
    // @match        file:///*
    // @run-at       document-start
    // @qute-js-world main
    // ==/UserScript==
    (function () {
  '';

  # After the library's injectProxy() (cut out of it at build time). It runs
  # only on Dark Reader's word, so a site Dark Reader is off for keeps its
  # page untouched; Dark Reader's own clean-up event takes it out again.
  proxyEnd = pkgs.writeText "darkreader-proxy-end.js" ''
      document.addEventListener("__matrix_darkreader__proxy", (event) => {
        const [styleSheets, customElements] = String(event.detail).split(",");
        injectProxy(styleSheets === "true", customElements === "true");
      });
      document.dispatchEvent(new CustomEvent("__matrix_darkreader__proxyReady"));
    })();
  '';

  start = pkgs.writeText "darkreader-start.js" ''
    (function () {
      const offKey = "matrix-darkreader-off";
      const options = ${options};

      function offHere() {
        try { return localStorage.getItem(offKey) === "1"; } catch (e) { return false; }
      }

      // Lets Dark Reader read stylesheets from other origins when CORS allows.
      DarkReader.setFetchMethod(window.fetch);

      // Dark from the first moment: the page's background is the theme's as
      // soon as <html> exists, before Dark Reader has read the page (it then
      // paints the same color). A site Dark Reader is off for gets white
      // instead, at no weight, so its own colors win: qutebrowser's empty
      // page is dark now (colors.webpage.bg), which a page with no background
      // of its own would otherwise keep, under black text.
      function early(css) {
        let style = document.getElementById("matrix-darkreader-early");
        if (!style) {
          style = document.createElement("style");
          style.id = "matrix-darkreader-early";
          document.documentElement.appendChild(style);
        }
        style.textContent = css;
      }
      const darkCss = "html { background-color: ${ui.bg} !important; color-scheme: dark; }";
      const lightCss = ":where(html) { background-color: #ffffff; color: #000000; }";

      globalThis.darkReaderOn = function () {
        try {
          early(darkCss);
          DarkReader.enable(options);
          localStorage.removeItem(offKey);
        } catch (e) {}
      };

      globalThis.darkReaderOff = function () {
        try {
          DarkReader.disable();
          early(lightCss);
          localStorage.setItem(offKey, "1");
        } catch (e) {}
      };

      globalThis.darkReaderToggle = function () {
        if (DarkReader.isEnabled()) darkReaderOff();
        else darkReaderOn();
      };

      // qutebrowser runs document-start scripts before <html> exists, and
      // Dark Reader needs it: wait for it, still before the page paints.
      function whenRoot(run) {
        if (document.documentElement) return run();
        const observer = new MutationObserver(() => {
          if (document.documentElement) {
            observer.disconnect();
            run();
          }
        });
        observer.observe(document, { childList: true });
      }

      whenRoot(() => {
        if (offHere()) {
          early(lightCss);
        } else {
          early(darkCss);
          DarkReader.enable(options);
        }
      });
    })();
  '';
in
# A folder with the two scripts (default.nix links each into greasemonkey/);
# the file names are what qutebrowser lists in :greasemonkey-reload.
pkgs.runCommand "darkreader-user-scripts" { } ''
  tar xzf ${src} package/darkreader.js
  # The helper's code, cut out of the library (it ends at the first line
  # closing it at its own depth; the file has Windows line ends).
  awk '/^    function injectProxy\(/ { found = 1 } found { print } found && /^    }\r?$/ { exit }' \
    package/darkreader.js > inject-proxy.js
  grep -q '__darkreader__inlineScriptsAllowed' inject-proxy.js \
    || { echo "darkreader.nix: no injectProxy() in Dark Reader ${version}" >&2; exit 1; }
  # The two places that work out a color built from variables (for a
  # property, background-color: rgb(...), and for a variable, --x: rgb(...)),
  # and the place that puts the helper in as an inline <script>. A newer Dark
  # Reader without these lines stops the build here.
  substituteInPlace package/darkreader.js \
    --replace-fail 'return modifier(value, theme);' \
      'return matrixDarkReaderKeepAlpha(sourceValue, modifier(value, theme));' \
    --replace-fail 'modifiedValue = colorModifier(value, theme);' \
      'modifiedValue = matrixDarkReaderKeepAlpha(sourceValue, colorModifier(value, theme));' \
    --replace-fail 'const proxyScript = createOrUpdateScript("darkreader--proxy");' \
      'const proxyScript = matrixDarkReaderProxy(enableStyleSheetsProxy, enableCustomElementRegistryProxy);'
  mkdir $out
  cat ${header} ${keepAlpha} ${proxyHandshake} package/darkreader.js ${start} > $out/darkreader.user.js
  cat ${proxyHeader} inject-proxy.js ${proxyEnd} > $out/darkreader-proxy.user.js
''
