# page-fill — the JavaScript the user scripts run in the page: fills its
# login or sign-up form, types into the focused field, puts a new password in
# place, or reads the login typed into the form so it can be saved. It also
# fills a payment card form (card-fill.nix's code, inside this script), or
# hands the card on to a payment frame of another site (card-frame.nix).
#
# Returns the script's text; default.nix writes it to a file. qutebrowser runs
# it with `:jseval --quiet --file`, which defines the functions below in
# jseval's own JavaScript world (the page's scripts cannot see them), and the
# next `:jseval` calls one with the values in base64, so no value ever reaches
# qutebrowser's command line as it is. What a function returns shows in
# qutebrowser's status bar. Used by matrix-bitwarden (bitwarden-script.nix)
# and qute-duck (duck-script.nix). Written without the two sequences a Nix ''
# string treats specially, so nothing here is escaped.
{ cardFill ? import ./card-fill.nix { }, ... }:

''
(function () {
  "use strict";
${cardFill}

  function decode(b64) {
    var bytes = Uint8Array.from(atob(b64), function (c) { return c.charCodeAt(0); });
    return new TextDecoder().decode(bytes);
  }

  /* The page's document and those of its frames from the same site; a frame
     from another site cannot be reached from here. */
  function documents() {
    var found = [document];
    for (var i = 0; i < found.length; i++) {
      var frames = found[i].querySelectorAll("iframe, frame");
      for (var j = 0; j < frames.length; j++) {
        try {
          if (frames[j].contentDocument) {
            found.push(frames[j].contentDocument);
          }
        } catch (e) {
          /* another site's frame */
        }
      }
    }
    return found;
  }

  function usable(el) {
    var view = el.ownerDocument.defaultView || window;
    return !el.disabled && !el.readOnly && el.getClientRects().length > 0
      && view.getComputedStyle(el).visibility !== "hidden";
  }

  function isText(el) {
    return ["text", "email", "tel"].indexOf(el.type) >= 0;
  }

  function isPassword(el) {
    return el && el.tagName === "INPUT" && el.type === "password";
  }

  /* Every visible, editable input of the page and its frames, in order. */
  function inputs() {
    var found = [];
    documents().forEach(function (doc) {
      Array.prototype.forEach.call(doc.querySelectorAll("input"), function (el) {
        if (usable(el)) {
          found.push(el);
        }
      });
    });
    return found;
  }

  /* The inputs of the same form as el (the same document's form-less ones
     when it has none). */
  function sameForm(all, el) {
    return all.filter(function (other) {
      return other.form === el.form && other.ownerDocument === el.ownerDocument;
    });
  }

  /* The focused element, inside frames from the same site too. */
  function focused() {
    var el = document.activeElement;
    while (el && (el.tagName === "IFRAME" || el.tagName === "FRAME")) {
      var inner = null;
      try {
        inner = el.contentDocument ? el.contentDocument.activeElement : null;
      } catch (e) {
        inner = null;
      }
      el = inner;
    }
    return el;
  }

  function editable(el) {
    if (!el) {
      return false;
    }
    if (el.isContentEditable) {
      return true;
    }
    if (el.tagName === "TEXTAREA") {
      return !el.disabled && !el.readOnly;
    }
    return el.tagName === "INPUT" && !el.disabled && !el.readOnly
      && ["text", "email", "tel", "password", "search", "url", "number"].indexOf(el.type) >= 0;
  }

  /* Marks the page while filling, so matrix-autofill.user.js
     (autofill-watch.nix) does not take a fill's focus moves for a person's. */
  function marking() {
    document.documentElement.setAttribute("data-matrix-filling", String(Date.now()));
  }

  /* Tells the page's own scripts the field changed, as typing would. */
  function changed(el) {
    el.dispatchEvent(new Event("input", { bubbles: true }));
    el.dispatchEvent(new Event("change", { bubbles: true }));
  }

  /* A whole new value, through the field's own value setter, so pages that
     watch the value (React and the like) see it too. */
  function put(el, value) {
    var view = el.ownerDocument.defaultView || window;
    var proto = el.tagName === "TEXTAREA" ? view.HTMLTextAreaElement.prototype : view.HTMLInputElement.prototype;
    el.focus();
    Object.getOwnPropertyDescriptor(proto, "value").set.call(el, value);
    changed(el);
  }

  /* The text or email field just before the password field in its form. */
  function userBefore(all, pass) {
    var group = sameForm(all, pass);
    var before = group.slice(0, group.indexOf(pass)).filter(isText);
    return before.length ? before[before.length - 1] : null;
  }

  /* Fills the form. The password field is the first visible, editable one;
     the username field is the text or email field just before it in the same
     form. On a page without a password field (one that asks for the username
     first) it is the focused text field, or else the first one. mode "signup"
     puts the password in every empty password field of that form too (the
     one that asks for it again). */
  globalThis.matrixFill = function (u64, p64, mode) {
    marking();
    var all = inputs();
    var pass = all.filter(isPassword)[0] || null;
    var user = null;
    if (pass) {
      user = userBefore(all, pass);
    } else {
      var active = focused();
      user = active && active.tagName === "INPUT" && isText(active) && usable(active)
        ? active
        : all.filter(isText)[0] || null;
    }

    var username = decode(u64);
    var password = decode(p64);
    var filled = [];
    if (user && username) {
      put(user, username);
      filled.push("username");
    }
    if (pass && password) {
      var targets = [pass];
      if (mode === "signup") {
        targets = sameForm(all, pass).filter(function (el) {
          return isPassword(el) && (el === pass || !el.value);
        });
      }
      targets.forEach(function (el) { put(el, password); });
      filled.push(targets.length > 1 ? "password (twice)" : "password");
    }
    if (!filled.length) {
      return "Bitwarden: no login field found here. Click in the field, then use Fill username or Fill password with Bitwarden";
    }
    return "Bitwarden: filled the " + filled.join(" and ");
  };

  /* Types text into the focused field at the cursor, the way the browser's
     own typing does (so undo and the page's listeners work), else by setting
     the value. */
  globalThis.matrixType = function (b64, what) {
    marking();
    var el = focused();
    if (!editable(el)) {
      return "No field is focused here. Click in the field, then pick it again";
    }
    var text = decode(b64);
    el.focus();
    var typed = false;
    try {
      typed = el.ownerDocument.execCommand("insertText", false, text);
    } catch (e) {
      typed = false;
    }
    if (!typed) {
      if (el.isContentEditable) {
        return "Could not type into this field";
      }
      try {
        el.setRangeText(text, el.selectionStart, el.selectionEnd, "end");
        changed(el);
      } catch (e) {
        /* email and number fields have no cursor to insert at */
        put(el, el.value + text);
      }
    }
    return "Typed the " + what;
  };

  /* A new password, in the focused password field and the empty password
     fields after it in its form (the one that asks for it again); with no
     password field focused, in the empty ones the page marks as new. The
     current password field of a change form is left alone. */
  globalThis.matrixNewPassword = function (p64) {
    marking();
    var all = inputs();
    var active = focused();
    var targets = [];
    if (isPassword(active) && usable(active)) {
      var group = sameForm(all, active);
      targets = [active].concat(group.slice(group.indexOf(active) + 1).filter(function (el) {
        return isPassword(el) && !el.value;
      }));
    } else {
      targets = all.filter(function (el) {
        return isPassword(el) && !el.value && el.autocomplete === "new-password";
      });
    }
    if (!targets.length) {
      return "Bitwarden: saved the new password in the vault. Click in the new password field, then use Fill password with Bitwarden";
    }
    var password = decode(p64);
    targets.forEach(function (el) { put(el, password); });
    return "Bitwarden: saved the new password in the vault and put it in " + targets.length
      + (targets.length > 1 ? " fields" : " field");
  };

  /* A card from the vault into the page's card form (the page and its frames
     of the same site); with none there and the keyboard in a frame of
     another site (a payment form, like Stripe's), the card goes to that
     frame and its site's frames beside it, where card-frame.nix fills it.
     c64: the card as JSON, in base64. */
  globalThis.matrixFillCard = function (c64) {
    marking();
    var card = JSON.parse(decode(c64));
    var filled = fillCard(cardDocuments(document), card);
    if (filled.length) {
      return "Bitwarden: filled the card's " + filled.join(", ");
    }
    if (cardHandOn(document, card)) {
      return "Bitwarden: the card went to the payment form (a frame of another site)";
    }
    return "Bitwarden: no card form here. In a payment form of another site, click in its card number field, then fill again";
  };

  /* Reads the login typed into the form, for matrix-bitwarden to save: the
     password field with a value (the focused one first) and the text or email
     field before it; on a page that asks for the username first, the focused
     text field. It is put on the page for a moment, as the attribute
     data-matrix-capture="<token>:<base64>", locked with the one-time pad
     pad64 (as long as the padded text, used once), so the page reads nothing
     from it; matrix-bitwarden reads it from the page's HTML and takes it off. */
  globalThis.matrixCapture = function (pad64, token) {
    var pad = Uint8Array.from(atob(pad64), function (c) { return c.charCodeAt(0); });
    var all = inputs();
    var active = focused();
    var pass = isPassword(active) && active.value ? active : all.filter(function (el) {
      return isPassword(el) && el.value;
    })[0] || null;
    var user = null;
    if (pass) {
      user = userBefore(all, pass);
    } else if (active && active.tagName === "INPUT" && isText(active)) {
      user = active;
    }
    var found = { user: user && user.value ? user.value : "", password: pass ? pass.value : "" };
    var text = new TextEncoder().encode(JSON.stringify(found));
    var marked = token + ":too-long";
    if (text.length <= pad.length) {
      var locked = new Uint8Array(pad.length);
      for (var i = 0; i < pad.length; i++) {
        locked[i] = (i < text.length ? text[i] : 32) ^ pad[i];
      }
      var binary = "";
      for (var k = 0; k < locked.length; k++) {
        binary += String.fromCharCode(locked[k]);
      }
      marked = token + ":" + btoa(binary);
    }
    document.documentElement.setAttribute("data-matrix-capture", marked);
  };
})();
''
