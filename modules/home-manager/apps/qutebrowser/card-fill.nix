# card-fill — the JavaScript that finds a page's payment card fields and
# fills them with a card from the vault. Not a script of its own: its text
# goes inside the scripts that use it (page-fill.nix, for the page and its
# frames of the same site; card-frame.nix, inside another site's payment
# frame; autofill-watch.nix, which only asks cardKind whether a focused
# field is a card's), each in its own function scope.
#
# How it works:
#   1. A field's kind comes from what the page says it is: its autocomplete
#      (cc-number, cc-name, cc-exp, cc-exp-month, cc-exp-year, cc-csc,
#      cc-type), else the words of its name, id, placeholder, label and
#      aria-label, in English and Turkish (kart numarası, son kullanma, …).
#   2. fillCard(documents, card) fills the forms that have a card number
#      field: the number (spread over several fields when the form splits
#      it into groups of four), the name on the card, the expiry (one field
#      as MM/YY, MM/YYYY or MMYY, by its placeholder and length; or a month
#      and a year, lists or fields), the security code and the brand's list.
#      Only fields of a form with a number field, so a birthday's month
#      elsewhere stays as it is. A value goes in through the field's own
#      setter, with input and change events, as typing would. In a payment
#      frame the card was handed to (loose), a form without a number field
#      is filled too: a form split over several frames has one field each.
#   3. It returns the names of what it filled ([] when the page has no card
#      form).
#   4. cardDocuments(document): a document and its frames of the same site
#      (another site's frame can't be reached from here). cardHandOn(document,
#      card): when the keyboard is in a frame of another site (a payment form
#      there, like Stripe's), the card goes to that frame, and to the frames
#      of that same site beside it (a form split over several frames), as a
#      message for card-frame.nix's script in them; only to the site the frame
#      was loaded from. It returns how many frames it went to.
# card: { number, cardholder, expMonth, expYear, code, brand }, as nx-vault's
# copy has a card (strings; any may be missing). Written without the two
# sequences a Nix '' string treats specially, so nothing here is escaped.
{ ... }:

''
  var CARD_AUTOCOMPLETE = {
    "cc-number": "number", "cc-name": "name", "cc-given-name": "name", "cc-family-name": "name",
    "cc-exp": "exp", "cc-exp-month": "month", "cc-exp-year": "year", "cc-csc": "code", "cc-type": "brand"
  };
  var CARD_WORDS = [
    ["code", /cvc|cvv|csc|\bcid\b|cvn|security.?code|card.?code|card.?verification|g(ü|u)venlik.?(kod|no)/],
    ["name", /card.?holder|holder.?name|name.?on.?card|nameoncard|cc.?name|kart.?sahib|kart.?(ü|u)zerindeki|kart.?(ü|u)st(ü|u)ndeki/],
    ["brand", /card.?type|card.?brand|cc.?type|kart.?t(ü|u)r|kart.?tip/],
    ["number", /card.?num|cardnum|cc.?num|ccnum|card.?no\b|cardno|kart.?no|kart.?numara|credit.?card|debit.?card|card.?pan\b|n(ú|u)mero.?de.?tarjeta|kartennummer/],
    /* One field for both (MM/YY): before the month's and the year's own words. */
    ["exp", /(mm|aa)\s*\/\s*(yy|yyyy)|exp(iry|iration)?.?date|son.?kullanma.?tarih|valid.?(thru|until)|\bskt\b|ge(ç|c)erlilik/],
    ["month", /month|son.?kullanma.{0,6}ay\b|exp.?mm\b|^\s*(mm|ay)\s*$|\bay\b/],
    ["year", /year|son.?kullanma.{0,6}y(ı|i)l|exp.?yy|^\s*(yy|yyyy|y(ı|i)l)\s*$|\by(ı|i)l\b/],
    ["exp", /exp|son.?kullanma/]
  ];

  function cardWords(el) {
    var doc = el.ownerDocument;
    var label = "";
    if (el.id) {
      try {
        var found = doc.querySelector("label[for=\"" + (window.CSS && CSS.escape ? CSS.escape(el.id) : el.id) + "\"]");
        label = found ? found.textContent : "";
      } catch (e) {
        label = "";
      }
    }
    var parent = el.closest ? el.closest("label") : null;
    if (parent) {
      label += " " + parent.textContent;
    }
    return [el.name, el.id, el.getAttribute("placeholder"), el.getAttribute("aria-label"),
            el.getAttribute("data-encrypted-name"), label].join(" ").toLowerCase();
  }

  /* What a card field is: number, name, exp, month, year, code, brand; "" for none. */
  function cardKind(el) {
    if (!el || (el.tagName !== "INPUT" && el.tagName !== "SELECT")) {
      return "";
    }
    if (el.tagName === "INPUT" && ["", "text", "tel", "number", "password", "month"].indexOf(el.type) < 0) {
      return "";
    }
    var tokens = (el.getAttribute("autocomplete") || "").toLowerCase().split(/\s+/);
    for (var i = 0; i < tokens.length; i++) {
      if (CARD_AUTOCOMPLETE[tokens[i]]) {
        return CARD_AUTOCOMPLETE[tokens[i]];
      }
    }
    var words = cardWords(el);
    for (var j = 0; j < CARD_WORDS.length; j++) {
      var kind = CARD_WORDS[j][0];
      /* A list is a month, a year or the brand; a field is never the brand. */
      if (el.tagName === "SELECT" ? ["month", "year", "brand"].indexOf(kind) < 0 : kind === "brand") {
        continue;
      }
      if (CARD_WORDS[j][1].test(words)) {
        return kind;
      }
    }
    return el.tagName === "SELECT" ? cardListKind(el) : "";
  }

  /* A list without words of its own: a month by its options (1 to 12), a
     year by its (this year's and the next ones). Only counts in a card form. */
  function cardListKind(select) {
    var numbers = [];
    Array.prototype.forEach.call(select.options, function (option) {
      var lead = ((option.value || option.textContent || "").trim()).match(/^\d+$/);
      if (lead) {
        numbers.push(parseInt(lead[0], 10));
      }
    });
    if (numbers.length < 5) {
      return "";
    }
    var now = new Date().getFullYear();
    if (numbers.every(function (n) { return n >= 1 && n <= 12; })) {
      return "month";
    }
    if (numbers.every(function (n) { return n >= now - 2 && n <= now + 30; })
        || numbers.every(function (n) { return n >= now % 100 - 2 && n <= now % 100 + 30; })) {
      return "year";
    }
    return "";
  }

  function cardUsable(el) {
    var view = el.ownerDocument.defaultView || window;
    return !el.disabled && !el.readOnly && el.getClientRects().length > 0
      && view.getComputedStyle(el).visibility !== "hidden";
  }

  function cardSet(el, value) {
    var view = el.ownerDocument.defaultView || window;
    var proto = el.tagName === "SELECT" ? view.HTMLSelectElement.prototype : view.HTMLInputElement.prototype;
    el.focus();
    Object.getOwnPropertyDescriptor(proto, "value").set.call(el, value);
    el.dispatchEvent(new Event("input", { bubbles: true }));
    el.dispatchEvent(new Event("change", { bubbles: true }));
  }

  /* A list's option for a number (a month, or a year as 2027 or 27), or for a brand's name. */
  function cardOption(select, wanted) {
    var options = Array.prototype.slice.call(select.options);
    for (var i = 0; i < options.length; i++) {
      var option = options[i];
      var texts = [option.value, option.textContent];
      for (var k = 0; k < texts.length; k++) {
        var text = (texts[k] || "").trim().toLowerCase();
        if (typeof wanted === "string") {
          if (text && (text === wanted || text.indexOf(wanted) === 0)) {
            return option.value;
          }
        } else {
          var lead = text.match(/^\d+/);
          if (lead && wanted.indexOf(parseInt(lead[0], 10)) >= 0) {
            return option.value;
          }
        }
      }
    }
    return null;
  }

  function cardExpiry(el, month, year) {
    var hint = ((el.getAttribute("placeholder") || "") + " " + (el.getAttribute("aria-label") || "")).toLowerCase();
    var max = el.maxLength > 0 ? el.maxLength : 0;
    var spaced = / \/ /.test(hint);
    var full = /yyyy/.test(hint) || (max === 7 && !spaced) || max === 9;
    var y = full ? year : year.slice(-2);
    if (el.type === "month") {
      return year + "-" + month;     /* <input type=month>: 2027-03 */
    }
    if (max === 4 || (max === 6 && full)) {
      return month + y;
    }
    return month + (spaced ? " / " : "/") + y;
  }

  /* A document and its frames of the same site, in order. */
  function cardDocuments(doc) {
    var found = [doc];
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

  /* The site (origin) a frame was loaded from, by its address; "" when it has none. */
  function cardFrameOrigin(frame) {
    try {
      var url = new URL(frame.getAttribute("src") || "", frame.ownerDocument.baseURI);
      return /^https?:$/.test(url.protocol) ? url.origin : "";
    } catch (e) {
      return "";
    }
  }

  /* The card to the focused frame of another site and that site's frames beside it; how many. */
  function cardHandOn(doc, card) {
    var el = doc.activeElement;
    while (el && (el.tagName === "IFRAME" || el.tagName === "FRAME")) {
      var inner = null;
      try {
        inner = el.contentDocument;
      } catch (e) {
        inner = null;
      }
      if (!inner) {
        break;   /* another site's frame: the card goes there */
      }
      el = inner.activeElement;
    }
    if (!el || (el.tagName !== "IFRAME" && el.tagName !== "FRAME")) {
      return 0;
    }
    var origin = cardFrameOrigin(el);
    if (!origin) {
      return 0;
    }
    var sent = 0;
    Array.prototype.forEach.call(el.ownerDocument.querySelectorAll("iframe, frame"), function (frame) {
      if ((frame === el || cardFrameOrigin(frame) === origin) && frame.contentWindow) {
        frame.contentWindow.postMessage({ matrixCard: card }, origin);
        sent += 1;
      }
    });
    return sent;
  }

  /* Fills the card forms of these documents; the names of what it filled.
     loose: also forms without a number field (a frame the card was handed to). */
  function fillCard(docs, card, loose) {
    var month = String(card.expMonth || "").replace(/\D/g, "");
    month = month ? ("0" + parseInt(month, 10)).slice(-2) : "";
    var year = String(card.expYear || "").replace(/\D/g, "");
    if (year.length === 2) {
      year = "20" + year;
    }
    var number = String(card.number || "").replace(/\D/g, "");
    var filled = {};
    docs.forEach(function (doc) {
      var fields = Array.prototype.filter.call(doc.querySelectorAll("input, select"), cardUsable);
      var kinds = fields.map(cardKind);
      /* The forms (or the document, for fields without one) that have a number field. */
      var forms = [];
      fields.forEach(function (el, i) {
        if ((kinds[i] === "number" || (loose && kinds[i])) && forms.indexOf(el.form) < 0) {
          forms.push(el.form);
        }
      });
      forms.forEach(function (form) {
        var mine = [];
        fields.forEach(function (el, i) {
          if (el.form === form && kinds[i]) {
            mine.push([el, kinds[i]]);
          }
        });
        var numbers = mine.filter(function (pair) { return pair[1] === "number"; }).map(function (pair) { return pair[0]; });
        if (number && numbers.length > 1 && numbers.every(function (el) { return el.maxLength > 0 && el.maxLength < number.length; })) {
          var at = 0;
          numbers.forEach(function (el) {
            cardSet(el, number.slice(at, at + el.maxLength));
            at += el.maxLength;
          });
          filled.number = true;
        } else if (number && numbers.length) {
          cardSet(numbers[0], number);
          filled.number = true;
        }
        mine.forEach(function (pair) {
          var el = pair[0];
          var kind = pair[1];
          if (kind === "name" && card.cardholder) {
            cardSet(el, card.cardholder);
            filled.name = true;
          } else if (kind === "code" && card.code) {
            cardSet(el, String(card.code));
            filled.code = true;
          } else if (kind === "exp" && month && year) {
            cardSet(el, cardExpiry(el, month, year));
            filled.expiry = true;
          } else if (kind === "month" && month) {
            var m = el.tagName === "SELECT" ? cardOption(el, [parseInt(month, 10)]) : month;
            if (m !== null) {
              cardSet(el, m);
              filled.expiry = true;
            }
          } else if (kind === "year" && year) {
            var short = el.tagName !== "SELECT" && (el.maxLength === 2 || /\byy\b/.test((el.getAttribute("placeholder") || "").toLowerCase()));
            var yv = el.tagName === "SELECT" ? cardOption(el, [parseInt(year, 10), parseInt(year.slice(-2), 10)])
              : (short ? year.slice(-2) : year);
            if (yv !== null) {
              cardSet(el, yv);
              filled.expiry = true;
            }
          } else if (kind === "brand" && card.brand && el.tagName === "SELECT") {
            var b = cardOption(el, String(card.brand).toLowerCase());
            if (b !== null) {
              cardSet(el, b);
            }
          }
        });
      });
    });
    return ["number", "name", "expiry", "code"].filter(function (what) { return filled[what]; });
  }
''
