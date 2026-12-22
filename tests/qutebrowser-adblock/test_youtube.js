// test_youtube.js — unit test of the adblock plugin's youtube.js, in Node:
// YouTube's answers lose their ads, the rest stays, and the patched functions
// still look like the browser's own.
//
//   node tests/qutebrowser-adblock/test_youtube.js
"use strict";
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const script = path.join(__dirname, "..", "..", "modules", "home-manager", "apps",
  "qutebrowser", "adblock-plugin", "youtube.js");

// A page as far as the script needs one; its timer is not started.
globalThis.window = globalThis;
globalThis.document = { querySelector: () => null, querySelectorAll: () => [] };
globalThis.setInterval = () => 0;
vm.runInThisContext(fs.readFileSync(script, "utf8"), { filename: script });

let failed = 0;
function check(name, ok) {
  console.log((ok ? "ok    " : "FAIL  ") + name);
  if (!ok) failed++;
}

(async () => {
  const parsed = JSON.parse('{"adPlacements":[1],"playerAds":[2],"adSlots":[3],"videoDetails":{"title":"t"}}');
  check("JSON.parse drops adPlacements, playerAds and adSlots",
    !("adPlacements" in parsed) && !("playerAds" in parsed) && !("adSlots" in parsed));
  check("JSON.parse keeps the rest", parsed.videoDetails.title === "t");

  const nested = JSON.parse('{"playerResponse":{"adPlacements":[1],"streamingData":{}}}');
  check("JSON.parse drops them inside playerResponse too",
    !("adPlacements" in nested.playerResponse) && "streamingData" in nested.playerResponse);

  check("JSON.parse still parses plain values", JSON.parse("[1,2]").length === 2 && JSON.parse("3") === 3);

  vm.runInThisContext('var ytInitialPlayerResponse = {"adSlots": [1], "videoDetails": {}};');
  check("the page's ytInitialPlayerResponse loses its ads",
    !("adSlots" in window.ytInitialPlayerResponse) && "videoDetails" in window.ytInitialPlayerResponse);

  const fromFetch = await new Response('{"playerAds":[1],"captions":{}}').json();
  check("fetch's Response.json() drops them", !("playerAds" in fromFetch) && "captions" in fromFetch);

  check("JSON.parse still looks like the browser's own",
    Function.prototype.toString.call(JSON.parse).includes("[native code]"));

  process.exit(failed ? 1 : 0);
})();
