# autofill-watch — the user script that asks for the vault's menus by
# itself: matrix-autofill.user.js, on every page, in qutebrowser's "user"
# JavaScript world (the page's own scripts cannot see it or what it reads).
#
# It says, as a console message autofill-hook.nix catches in config.py:
#   login / signup  a login or sign-up field was focused (a password field, or
#                   the username or email field of a form with one, or one
#                   marked as a username); once per form, and not for a field
#                   that has a value already
#   code            a one-time code field was focused; once per form
#   card            a payment card field was focused (a card number field, or
#                   another card field of a form with one: card-fill.nix's
#                   cardKind); once per form
#   passkey         the page asks for a passkey (passkey-shim.nix keeps the
#                   request on the page), not the quiet kind; once per request
#   save            a login was sent (the form submitted, Enter in its
#                   password field, or its sign-in button clicked): its
#                   username and password, for matrix-bitwarden to offer to
#                   save it when the vault does not have it yet
# Only while the page has the keyboard (document.hasFocus), and not while
# page-fill.nix fills fields (it marks the page with data-matrix-filling), so
# a fill does not ask again. Written without the two sequences a Nix ''
# string treats specially, so nothing here is escaped.
{ cardFill ? import ./card-fill.nix { }, ... }:

''
// ==UserScript==
// @name         Matrix autofill
// @description  Opens the vault's menus by themselves: login and code fields, passkeys, logins sent
// @match        *://*/*
// @run-at       document-start
// @noframes
// @qute-js-world user
// ==/UserScript==
(function () {
  "use strict";
  var PREFIX = "matrix-autofill:";
  var say = console.log.bind(console);   /* this world's own console, which the page cannot see */
  var asked = new WeakMap();   /* form (or the document, for fields without one) -> kinds asked for */
  var passkeys = {};           /* the passkey requests asked for, by id */
  var offered = "";            /* the last login offered for saving */
${cardFill}

  function ask(data) {
    say(PREFIX + JSON.stringify(data));
  }

  /* page-fill is filling: the focus moves it makes are no one's request. */
  function filling() {
    var root = document.documentElement;
    return Date.now() - Number((root && root.getAttribute("data-matrix-filling")) || 0) < 3000;
  }

  function visible(el) {
    return el.getClientRects().length > 0 && getComputedStyle(el).visibility !== "hidden";
  }

  function words(el) {
    return [el.name, el.id, el.placeholder, el.getAttribute("aria-label"), el.className].join(" ").toLowerCase();
  }

  function passwordsIn(scope) {
    return Array.prototype.filter.call(scope.querySelectorAll("input[type=password]"), visible);
  }

  function scopeOf(el) {
    return el.form || document;
  }

  function isCode(el) {
    if ((el.autocomplete || "").toLowerCase().indexOf("one-time-code") >= 0) {
      return true;
    }
    return /(^|[^a-z])(otp|totp|2fa|mfa|tfa)([^a-z]|$)|one.?time|verification.?code|auth(entication|enticator)?.?code|security.?code|two.?factor/
      .test(words(el));
  }

  function isSignup(el) {
    var scope = scopeOf(el);
    if (passwordsIn(scope).length >= 2) {
      return true;
    }
    if (Array.prototype.some.call(scope.querySelectorAll("input[autocomplete~=new-password]"), visible)) {
      return true;
    }
    var form = el.form;
    var text = (form ? [form.action, form.id, form.className].join(" ") : location.pathname).toLowerCase();
    return /sign.?up|register|registration|create.?account|join|kaydol/.test(text);
  }

  /* A payment card's field: its number, or another card field (name, expiry,
     security code) of a form that has a number field. */
  function isCard(el) {
    var kind = cardKind(el);
    if (!kind || kind === "brand" || el.disabled || el.readOnly) {
      return false;
    }
    return kind === "number" || Array.prototype.some.call(scopeOf(el).querySelectorAll("input"), function (other) {
      return cardKind(other) === "number" && visible(other);
    });
  }

  function kindOf(el) {
    if (isCard(el)) {
      return "card";   /* before the one-time code: a card's security code is no such code */
    }
    if (!(el instanceof HTMLInputElement) || el.disabled || el.readOnly) {
      return null;
    }
    if (["text", "email", "tel", "password", "number"].indexOf(el.type) < 0) {
      return null;
    }
    if (isCode(el)) {
      return "code";
    }
    if (el.type === "password") {
      return isSignup(el) ? "signup" : "login";
    }
    if (el.type !== "number" && (passwordsIn(scopeOf(el)).length
        || /(^|\s)(username|webauthn)(\s|$)/.test((el.autocomplete || "").toLowerCase()))) {
      return isSignup(el) ? "signup" : "login";
    }
    return null;
  }

  /* A field was focused: its menu, once per form and kind (code), or once
     per form for login and sign-up. */
  document.addEventListener("focusin", function (event) {
    var el = event.target;
    var kind = kindOf(el);
    if (!kind || el.value || filling() || !document.hasFocus()) {
      return;
    }
    var key = el.form || document;
    var kinds = asked.get(key) || "";
    var group = kind === "code" || kind === "card" ? kind : "login";
    if (kinds.indexOf(group) >= 0) {
      return;
    }
    asked.set(key, kinds + " " + group);
    ask({ kind: kind });
  }, true);

  /* The text or email field with a value just before the password field. */
  function userBefore(pass) {
    var fields = Array.prototype.filter.call(scopeOf(pass).querySelectorAll("input"), visible);
    var before = fields.slice(0, fields.indexOf(pass)).filter(function (el) {
      return ["text", "email", "tel"].indexOf(el.type) >= 0 && el.value && !isCode(el);
    });
    return before.length ? before[before.length - 1] : null;
  }

  /* A login was sent: offered for saving, once for each username and
     password. */
  function offerSave(scope) {
    var filled = passwordsIn(scope).filter(function (el) { return el.value; });
    if (!filled.length) {
      return;
    }
    var pass = filled[0];
    var user = userBefore(pass);
    var login = (user ? user.value : "") + "\n" + pass.value;
    if (login === offered) {
      return;
    }
    offered = login;
    ask({ kind: "save", user: user ? user.value : "", password: pass.value, signup: isSignup(pass) });
  }

  document.addEventListener("submit", function (event) {
    offerSave(event.target);
  }, true);

  document.addEventListener("keydown", function (event) {
    var el = event.target;
    if (event.key === "Enter" && el instanceof HTMLInputElement && el.type === "password") {
      offerSave(scopeOf(el));
    }
  }, true);

  document.addEventListener("click", function (event) {
    var button = event.target.closest && event.target.closest("button, input[type=submit], [role=button]");
    if (!button) {
      return;
    }
    var form = button.form || button.closest("form");
    if (form && button.type === "submit") {
      offerSave(form);
    } else if (!form && /log.?in|sign.?in|sign.?up|register|create|continue|next|submit|giri|kaydol|devam/i
        .test((button.textContent || "") + " " + (button.value || ""))) {
      offerSave(document);
    }
  }, true);

  /* A passkey request on the page (passkey-shim.nix): its menu, unless the
     page asks quietly, which the login menu offers instead. */
  function watchPasskeys(root) {
    new MutationObserver(function () {
      var raw = root.getAttribute("data-matrix-passkey");
      if (!raw) {
        return;
      }
      var request;
      try {
        request = JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(raw), function (c) { return c.charCodeAt(0); })));
      } catch (e) {
        return;
      }
      if (passkeys[request.id] || request.mediation === "conditional" || !document.hasFocus()) {
        return;
      }
      passkeys[request.id] = true;
      ask({ kind: "passkey" });
    }).observe(root, { attributes: true, attributeFilter: ["data-matrix-passkey"] });
  }

  if (document.documentElement) {
    watchPasskeys(document.documentElement);
  } else {
    var waiting = new MutationObserver(function () {
      if (document.documentElement) {
        waiting.disconnect();
        watchPasskeys(document.documentElement);
      }
    });
    waiting.observe(document, { childList: true });
  }
})();
''
