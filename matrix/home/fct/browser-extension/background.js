// fct downloads — every download the browser starts is handed to aria2c
// through fct (fct-browser-host, then fct-download), so it shows in
// `fct status` and the bar like a download typed in the shell.
//
// For each new download:
//   1. Left to the browser: when the button has it off, in a private window
//      (the add-on is not allowed there), an address aria2c cannot fetch
//      (blob:, data:, file:), a page saved with "Save Page As" (text/html),
//      an answer to a form (POST: aria2c cannot send the form again), and a
//      download started again within 10 minutes of being handed over (aria2c
//      probably failed on it; fct-download's notification says so).
//   2. Otherwise its cookies are read (the site's login), the browser's
//      download is stopped and taken off its list, and the address, the file
//      the browser picked, the referrer, the user agent and the cookies go to
//      fct-browser-host, which starts fct-download.
//   3. If that fails (no fct-browser-host), the browser downloads it again
//      by itself.
"use strict";

const HOST = "fct_downloads";
const AGAIN_MS = 10 * 60 * 1000;
const POST_MS = 2 * 60 * 1000;

let enabled = true;
let browserName = "the browser";
const handed = new Map();   // address -> when it was handed over
const posted = new Map();   // address -> when a form was sent to it

function forgetOld(map, ms) {
  const now = Date.now();
  for (const [key, time] of map) {
    if (now - time > ms) map.delete(key);
  }
}

function showState() {
  browser.browserAction.setBadgeText({ text: enabled ? "" : "off" });
  browser.browserAction.setTitle({
    title: enabled
      ? "Downloads go to aria2c (fct status shows them). Click to let the browser download by itself."
      : "The browser downloads by itself. Click to send downloads to aria2c (fct)."
  });
}

browser.storage.local.get("enabled").then(saved => {
  enabled = saved.enabled !== false;
  showState();
});

browser.runtime.getBrowserInfo().then(info => {
  if (info && info.name) browserName = info.name;
}).catch(() => {});

browser.browserAction.onClicked.addListener(() => {
  enabled = !enabled;
  browser.storage.local.set({ enabled });
  showState();
});

// A form's answer that turns out to be a file: only the browser can send the
// form again, so those downloads stay with it.
browser.webRequest.onBeforeRequest.addListener(details => {
  if (details.method !== "GET") {
    forgetOld(posted, POST_MS);
    posted.set(details.url, Date.now());
  }
}, { urls: ["<all_urls>"], types: ["main_frame", "sub_frame"] });

// The site's cookies for this address, as a Netscape cookie file (aria2c's
// --load-cookies). A cookie that lasts the session gets a day: it is used now
// and the file is deleted when the download ends.
async function cookieText(item) {
  let cookies = [];
  try {
    cookies = await browser.cookies.getAll({
      url: item.url,
      storeId: item.cookieStoreId,
      firstPartyDomain: null
    });
  } catch (e) {
    try {
      cookies = await browser.cookies.getAll({ url: item.url });
    } catch (e2) {
      cookies = [];
    }
  }
  const day = Math.floor(Date.now() / 1000) + 86400;
  const lines = [];
  for (const c of cookies) {
    if (/[\t\r\n]/.test(c.name + c.value + c.domain + c.path)) continue;
    const bare = c.domain.replace(/^\./, "");
    lines.push([
      c.hostOnly ? bare : "." + bare,
      c.hostOnly ? "FALSE" : "TRUE",
      c.path || "/",
      c.secure ? "TRUE" : "FALSE",
      c.session || !c.expirationDate ? day : Math.floor(c.expirationDate),
      c.name,
      c.value
    ].join("\t"));
  }
  return lines.join("\n");
}

function baseName(path) {
  return path.split("/").pop();
}

async function takeOver(item) {
  if (!enabled) return;
  if (item.byExtensionId === browser.runtime.id) return;   // this add-on's own retry (3 above)
  if (item.incognito) return;
  if (item.state !== "in_progress") return;
  if (!/^(https?|ftp):/i.test(item.url)) return;
  if (/^(text\/html|application\/xhtml\+xml)\b/i.test(item.mime || "")) return;
  if (!item.filename || !item.filename.startsWith("/")) return;

  forgetOld(handed, AGAIN_MS);
  forgetOld(posted, POST_MS);
  if (handed.has(item.url)) {
    handed.delete(item.url);
    return;
  }
  if (posted.has(item.url)) return;

  const cookies = await cookieText(item);
  try {
    await browser.downloads.cancel(item.id);
  } catch (e) {
    // Finished or failed already; looked at below.
  }
  const [now] = await browser.downloads.search({ id: item.id });
  if (now && now.state === "complete") return;   // done before it could be stopped: the browser's file stays
  await browser.downloads.erase({ id: item.id }).catch(() => {});

  handed.set(item.url, Date.now());
  let reply;
  try {
    reply = await browser.runtime.sendNativeMessage(HOST, {
      url: item.url,
      out: item.filename,
      referrer: item.referrer || "",
      userAgent: navigator.userAgent,
      cookies,
      from: browserName
    });
  } catch (e) {
    reply = { ok: false, error: String(e) };
  }
  if (reply && reply.ok) return;

  handed.delete(item.url);
  console.warn("fct downloads: could not hand it to fct, the browser downloads it:", item.url, reply && reply.error);
  await browser.downloads.download({
    url: item.url,
    filename: baseName(item.filename),
    conflictAction: "uniquify"
  }).catch(e => console.error("fct downloads: the browser could not start it again either:", e));
}

browser.downloads.onCreated.addListener(item => {
  takeOver(item).catch(e => console.error("fct downloads:", e));
});
