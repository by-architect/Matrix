// youtube.js — no ads in YouTube's videos, for qutebrowser's adblock plugin
// (__init__.py). It goes into YouTube's pages, in the page's own JavaScript
// world, before YouTube's own scripts run, and only while adblock is on there.
//
// YouTube's answer about a video names its ads (adPlacements, adSlots,
// playerAds, also inside playerResponse). They are taken out before the
// player reads them, which is what uBlock Origin's YouTube rules do too:
//   1. the first video's answer, written into the page as
//      `var ytInitialPlayerResponse = {...}`;
//   2. later videos' answers, read with JSON.parse or fetch's Response.json().
// An ad that still starts (one YouTube puts into the video itself) is run to
// its end at once.
(function () {
  "use strict";
  if (window.__matrixYoutubeAds) return;
  window.__matrixYoutubeAds = true;

  const AD_KEYS = ["adPlacements", "adSlots", "playerAds"];

  function prune(value) {
    if (!value || typeof value !== "object") return value;
    for (const target of [value, value.playerResponse]) {
      if (target && typeof target === "object") {
        for (const key of AD_KEYS) {
          if (key in target) delete target[key];
        }
      }
    }
    return value;
  }

  // 1. The first answer, set by YouTube's own script as a global variable.
  let initial;
  try {
    Object.defineProperty(window, "ytInitialPlayerResponse", {
      configurable: true,
      get() { return initial; },
      set(value) { initial = prune(value); },
    });
  } catch (e) {}

  // 2. Later answers. Proxies, so the functions still look like the browser's
  //    own to a page that checks.
  try {
    JSON.parse = new Proxy(JSON.parse, {
      apply(target, self, args) {
        const result = Reflect.apply(target, self, args);
        try { prune(result); } catch (e) {}
        return result;
      },
    });
  } catch (e) {}
  try {
    Response.prototype.json = new Proxy(Response.prototype.json, {
      apply(target, self, args) {
        return Reflect.apply(target, self, args).then((result) => {
          try { prune(result); } catch (e) {}
          return result;
        });
      },
    });
  } catch (e) {}

  // An ad that plays anyway: jump to its end (the ad and the video share one
  // <video>, so it is not muted), and press skip when YouTube offers it.
  setInterval(() => {
    const player = document.querySelector(".html5-video-player.ad-showing");
    if (!player) return;
    const video = player.querySelector("video");
    if (video && isFinite(video.duration) && video.duration > 0 && video.currentTime < video.duration - 0.1) {
      video.currentTime = video.duration;
    }
    for (const button of document.querySelectorAll(".ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern")) {
      button.click();
    }
  }, 500);
})();
