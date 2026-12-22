# card-frame — the user script matrix-card-frame.user.js: fills a payment
# form inside another site's frame (Stripe's, iyzico's, a bank's) with a card
# from the vault.
#
# How it works:
#   1. qutebrowser's :jseval reaches the page and its frames of the same site
#      only, so a card form in a frame of another site is out of page-fill's
#      reach. This script runs in every frame (not the page itself), in
#      qutebrowser's "user" JavaScript world (the frame's own scripts can't
#      see it), and waits for a card.
#   2. When "Fill card with Bitwarden" finds no card form it can reach, and
#      the keyboard is in a frame of another site, page-fill hands the card
#      to that frame, and to the frames of the same site beside it (a form
#      split over several frames), as a message (card-fill.nix, cardHandOn).
#   3. Here the card fills the frame's card form (card-fill.nix, fillCard),
#      or goes on the same way to the frame inside it that has the keyboard.
#      Only a message from the frame's own parent counts.
# cardFill: card-fill.nix's text. Written without the two sequences a Nix ''
# string treats specially, so nothing here is escaped.
{ cardFill }:

''
// ==UserScript==
// @name         Matrix card frame
// @description  Fills a payment form in another site's frame with a card from the vault (Fill card with Bitwarden)
// @match        *://*/*
// @run-at       document-end
// @qute-js-world user
// ==/UserScript==
(function () {
  "use strict";
  if (window.top === window) {
    return;   /* the page itself: page-fill.nix fills it */
  }
${cardFill}
  window.addEventListener("message", function (event) {
    var data = event.data;
    if (event.source !== window.parent || !data || typeof data !== "object"
        || !data.matrixCard || typeof data.matrixCard !== "object") {
      return;
    }
    var card = data.matrixCard;
    var root = document.documentElement;
    if (root) {
      root.setAttribute("data-matrix-filling", String(Date.now()));
    }
    if (!fillCard(cardDocuments(document), card, true).length) {
      cardHandOn(document, card);
    }
  });
})();
''
