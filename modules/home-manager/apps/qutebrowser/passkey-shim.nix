# passkey-shim — the user script that stands in for the browser's passkey
# dialog, which qutebrowser does not have: passkeys come from the vault.
#
# It runs in every page (the page's own JavaScript world, before the page's
# scripts) and takes over navigator.credentials.get and create for passkeys:
#   1. A request is kept on the page, as the attribute data-matrix-passkey of
#      <html> (base64 JSON: the challenge, the site's id, the accounts it
#      knows). A request that is not the quiet kind (a site asking on its own,
#      "conditional") shows a small note, and matrix-autofill.user.js opens
#      the passkey menu (else: Alt+Enter, then Passkey).
#   2. matrix-bitwarden passkey (bitwarden-script.nix) reads it from the
#      page's HTML, makes the answer with a passkey from the vault (or a new
#      one, saved there first) and hands it back with
#      __matrixPasskey.respond(id, base64 JSON); __matrixPasskey.fail ends it
#      with an error. The page gets a PublicKeyCredential, as from a browser.
#   3. The site's own address comes from qutebrowser, never from here, so a
#      page that tampers with any of this gets nothing for another site.
# Everything else (passwords saved in the browser, a request with no
# passkey) goes on to the browser's own code. Written without the two
# sequences a Nix '' string treats specially, so nothing here is escaped.
{ lib }:

let
  # Its colors (dark).
  ui = {
    accent = "#4aa5f0";
    bg = "#232324";
    border = "#3a3d45";
    fg = "#c6c6c6";
  };
in
''
// ==UserScript==
// @name         Matrix passkeys
// @description  Passkeys from the vault, in place of the browser's passkey dialog
// @match        *://*/*
// @run-at       document-start
// @noframes
// @qute-js-world main
// ==/UserScript==
(function () {
  "use strict";
  var container = window.CredentialsContainer && window.CredentialsContainer.prototype;
  if (!container || !window.PublicKeyCredential || !window.isSecureContext) {
    return;
  }
  var nativeGet = container.get;
  var nativeCreate = container.create;
  var pending = null;
  var count = 0;
  var note = null;

  function bytes(source) {
    if (source instanceof ArrayBuffer) {
      return new Uint8Array(source);
    }
    if (ArrayBuffer.isView(source)) {
      return new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
    }
    throw new TypeError("A passkey request needs an ArrayBuffer or a typed array here.");
  }

  function binary(list) {
    var text = "";
    for (var i = 0; i < list.length; i++) {
      text += String.fromCharCode(list[i]);
    }
    return text;
  }

  function b64url(source) {
    return btoa(binary(bytes(source))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  }

  function buffer(text) {
    text = text.replace(/-/g, "+").replace(/_/g, "/");
    while (text.length % 4) {
      text += "=";
    }
    var raw = atob(text);
    var out = new Uint8Array(raw.length);
    for (var i = 0; i < raw.length; i++) {
      out[i] = raw.charCodeAt(i);
    }
    return out.buffer;
  }

  function fromUtf8b64(text) {
    return new TextDecoder().decode(new Uint8Array(buffer(text)));
  }

  function showNote(text) {
    hideNote();
    var host = document.createElement("div");
    host.style.cssText = "all: initial; position: fixed; z-index: 2147483647; right: 16px; bottom: 16px;";
    var shadow = host.attachShadow({ mode: "closed" });
    var box = document.createElement("div");
    box.style.cssText = "font: 14px sans-serif; color: ${ui.fg}; background: ${ui.bg}; border: 1px solid ${ui.border};"
      + " border-radius: 8px; padding: 10px 14px; box-shadow: 0 4px 16px rgba(0, 0, 0, 0.4);";
    box.textContent = text;
    var cancel = document.createElement("button");
    cancel.textContent = "Cancel";
    cancel.style.cssText = "margin-left: 12px; font: inherit; color: ${ui.accent}; background: none;"
      + " border: 1px solid ${ui.border}; border-radius: 6px; padding: 2px 8px; cursor: pointer;";
    cancel.addEventListener("click", function () {
      fail(pending && pending.id, "NotAllowedError", "The passkey request was cancelled.");
    });
    box.appendChild(cancel);
    shadow.appendChild(box);
    (document.body || document.documentElement).appendChild(host);
    note = host;
  }

  function hideNote() {
    if (note) {
      note.remove();
      note = null;
    }
  }

  function finish() {
    pending = null;
    if (document.documentElement) {
      document.documentElement.removeAttribute("data-matrix-passkey");
    }
    hideNote();
  }

  function start(options, request) {
    if (pending) {
      var old = pending;
      finish();
      old.reject(new DOMException("Another passkey request took its place.", "NotAllowedError"));
    }
    count += 1;
    request.id = count + "-" + Math.random().toString(36).slice(2, 10);
    return new Promise(function (resolve, reject) {
      var me = { id: request.id, resolve: resolve, reject: reject };
      var signal = options.signal;
      if (signal && signal.aborted) {
        reject(signal.reason || new DOMException("The passkey request was aborted.", "AbortError"));
        return;
      }
      if (signal) {
        signal.addEventListener("abort", function () {
          if (pending === me) {
            finish();
            reject(signal.reason || new DOMException("The passkey request was aborted.", "AbortError"));
          }
        });
      }
      pending = me;
      var text = new TextEncoder().encode(JSON.stringify(request));
      document.documentElement.setAttribute("data-matrix-passkey", btoa(binary(text)));
      if (request.mediation !== "conditional") {
        showNote(request.type === "create"
          ? "This site wants to save a passkey: pick where in the menu (or Alt+Enter, then Passkey)"
          : "This site asks for a passkey: pick it in the menu (or Alt+Enter, then Passkey)");
      }
    });
  }

  container.get = function (options) {
    if (!options || !options.publicKey) {
      return nativeGet.apply(this, arguments);
    }
    try {
      var key = options.publicKey;
      return start(options, {
        type: "get",
        rpId: key.rpId || location.hostname,
        challenge: b64url(key.challenge),
        allow: (key.allowCredentials || []).map(function (c) { return b64url(c.id); }),
        userVerification: key.userVerification || "preferred",
        appid: !!(key.extensions && key.extensions.appid),
        mediation: options.mediation || "optional",
        origin: location.origin
      });
    } catch (e) {
      return Promise.reject(e);
    }
  };

  container.create = function (options) {
    if (!options || !options.publicKey) {
      return nativeCreate.apply(this, arguments);
    }
    try {
      var key = options.publicKey;
      var selection = key.authenticatorSelection || {};
      var resident = selection.residentKey
        || (selection.requireResidentKey === true || selection.requireResidentKey === "true" ? "required" : "discouraged");
      return start(options, {
        type: "create",
        rp: { id: key.rp.id || location.hostname, name: key.rp.name || "" },
        user: { id: b64url(key.user.id), name: key.user.name || "", displayName: key.user.displayName || "" },
        challenge: b64url(key.challenge),
        algs: (key.pubKeyCredParams || []).map(function (p) { return p.alg; }),
        exclude: (key.excludeCredentials || []).map(function (c) { return b64url(c.id); }),
        residentKey: resident,
        userVerification: selection.userVerification || "preferred",
        credProps: !!(key.extensions && key.extensions.credProps),
        mediation: options.mediation || "optional",
        origin: location.origin
      });
    } catch (e) {
      return Promise.reject(e);
    }
  };

  /* The vault's passkeys are always there, and can be asked for quietly. */
  PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable = function () { return Promise.resolve(true); };
  PublicKeyCredential.isConditionalMediationAvailable = function () { return Promise.resolve(true); };
  PublicKeyCredential.getClientCapabilities = function () {
    return Promise.resolve({
      conditionalCreate: false, conditionalGet: true, hybridTransport: false, passkeyPlatformAuthenticator: true,
      userVerifyingPlatformAuthenticator: true, relatedOrigins: false, signalAllAcceptedCredentials: false,
      signalCurrentUserDetails: false, signalUnknownCredential: false
    });
  };

  /* Own values in place of the prototype's getters, writable as the
     browser's own credential is: a page may set toJSON on it (GitHub's
     webauthn-json does), which a read-only one refuses with a TypeError. */
  function define(object, values) {
    Object.keys(values).forEach(function (name) {
      Object.defineProperty(object, name, { value: values[name], enumerable: true, configurable: true, writable: true });
    });
    return object;
  }

  /* The answer as the browser gives it: a PublicKeyCredential with its
     response, binary values as ArrayBuffers, and toJSON for the libraries
     that send it on as it is. */
  function credentialFrom(data) {
    var response;
    var json;
    if (data.type === "create") {
      response = define(Object.create(AuthenticatorAttestationResponse.prototype), {
        clientDataJSON: buffer(data.clientDataJSON),
        attestationObject: buffer(data.attestationObject),
        getTransports: function () { return data.transports.slice(); },
        getAuthenticatorData: function () { return buffer(data.authenticatorData); },
        getPublicKey: function () { return buffer(data.publicKey); },
        getPublicKeyAlgorithm: function () { return data.publicKeyAlgorithm; }
      });
      json = {
        clientDataJSON: data.clientDataJSON, attestationObject: data.attestationObject,
        authenticatorData: data.authenticatorData, transports: data.transports.slice(),
        publicKey: data.publicKey, publicKeyAlgorithm: data.publicKeyAlgorithm
      };
    } else {
      response = define(Object.create(AuthenticatorAssertionResponse.prototype), {
        clientDataJSON: buffer(data.clientDataJSON),
        authenticatorData: buffer(data.authenticatorData),
        signature: buffer(data.signature),
        userHandle: data.userHandle ? buffer(data.userHandle) : null
      });
      json = {
        clientDataJSON: data.clientDataJSON, authenticatorData: data.authenticatorData,
        signature: data.signature, userHandle: data.userHandle || undefined
      };
    }
    return define(Object.create(PublicKeyCredential.prototype), {
      id: data.id,
      rawId: buffer(data.rawId),
      type: "public-key",
      response: response,
      authenticatorAttachment: "platform",
      getClientExtensionResults: function () { return JSON.parse(JSON.stringify(data.extensions || {})); },
      toJSON: function () {
        return {
          id: data.id, rawId: data.rawId, type: "public-key", authenticatorAttachment: "platform",
          response: json, clientExtensionResults: JSON.parse(JSON.stringify(data.extensions || {}))
        };
      }
    });
  }

  function respond(id, payload) {
    if (!pending || pending.id !== id) {
      return "Bitwarden: the site had ended its passkey request before the answer came (it cancelled or replaced it): try again";
    }
    var me = pending;
    var credential;
    try {
      credential = credentialFrom(JSON.parse(fromUtf8b64(payload)));
    } catch (e) {
      finish();
      me.reject(new DOMException("The passkey answer could not be read.", "UnknownError"));
      return "Bitwarden: the page could not read the passkey answer";
    }
    finish();
    me.resolve(credential);
    return "Bitwarden: the site took the passkey; it checks it now";
  }

  function fail(id, name, message) {
    if (!pending || (id && pending.id !== id)) {
      return;
    }
    var me = pending;
    finish();
    me.reject(new DOMException(message, name));
  }

  Object.defineProperty(window, "__matrixPasskey", { value: Object.freeze({ respond: respond, fail: fail }) });
})();
''
