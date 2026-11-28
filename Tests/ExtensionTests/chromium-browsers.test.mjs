import test from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox, CHROME_UA } = require("./support/background-sandbox.cjs");

const EDGE_UA = `${CHROME_UA} Edg/131.0.0.0`;
const BRAVE = { brave: { isBrave: async () => true } };
const brands = (...names) => ({ brands: names.map((brand) => ({ brand, version: "131" })) });

let requestCounter = 0;
const nextId = () => `chromium-${++requestCounter}`;

function withSandbox(t, options = {}) {
  const sandbox = createBackgroundSandbox({ tabs: [], ...options });
  t.after(() => sandbox.dispose());
  return sandbox;
}

async function waitFor(condition, timeoutMs = 2000) {
  const startedAt = Date.now();
  while (Date.now() - startedAt < timeoutMs) {
    if (condition()) return true;
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  return condition();
}

async function sentHello(sb) {
  sb.markReady();
  await sb.call("sendHello");
  const hello = sb.sent.find((frame) => frame.type === "hello");
  assert.ok(hello, "no hello frame");
  return hello;
}

// The app's `ready` after a successful handshake, with any extra fields.
async function deliverReady(sb, fields = {}) {
  assert.ok(await waitFor(() => sb.eval("Boolean(state.ws && state.ws.onmessage)")), "the bridge never opened its socket");
  sb.eval(`state.keyLoaded = true; state.hasKey = true; state.ws.readyState = WebSocket.OPEN; state.authState = "authenticating"; state.awaitingAuthResult = true;`);
  sb.eval(`state.ws.onmessage({ data: ${JSON.stringify(JSON.stringify({ type: "ready", ...fields }))} })`);
  assert.equal(sb.eval("state.authState"), "ready");
}

// browser_open activate-only on a restricted tab: the stand-in snapshot with the native-fallback guidance.
async function restrictedActivation(sb, tabId) {
  const { response } = await sb.request({
    type: "request", id: nextId(), command: "open", url: "", tabId, newTab: false, activate: true
  });
  assert.equal(response.ok, true, JSON.stringify(response.error));
  assert.equal(response.restricted, true);
  return response.snapshot;
}

// --- Detection ---------------------------------------------------------------------------------------------------

test("detectBrowserFlavor reads the user agent, navigator.brave and the brands", (t) => {
  const sb = withSandbox(t);
  const flavor = (nav) => sb.call("detectBrowserFlavor", nav);

  assert.equal(flavor({ userAgent: CHROME_UA, userAgentData: brands("Google Chrome", "Chromium", "Not_A Brand") }), "chrome");
  assert.equal(flavor({ userAgent: CHROME_UA, userAgentData: brands("Microsoft Edge", "Chromium", "Not_A Brand") }), "edge");
  assert.equal(flavor({ userAgent: CHROME_UA, userAgentData: brands("Brave", "Chromium", "Not_A Brand") }), "brave");
  assert.equal(flavor({ userAgent: CHROME_UA, userAgentData: brands("Opera", "Chromium", "Not_A Brand") }), "opera");
  assert.equal(flavor({ userAgent: CHROME_UA, ...BRAVE }), "brave");
  assert.equal(flavor({ userAgent: EDGE_UA }), "edge");

  // Arc, Chromium and Chrome's Beta, Dev and Canary builds look like Chrome from inside the browser.
  assert.equal(flavor({ userAgent: CHROME_UA, userAgentData: brands("Chromium", "Not_A Brand") }), "chrome");
  assert.equal(flavor({ userAgent: CHROME_UA }), "chrome");
  // Odd values never break the worker: they mean Chrome.
  assert.equal(flavor({ userAgent: CHROME_UA, userAgentData: { brands: "Brave" } }), "chrome");
  assert.equal(flavor({ userAgent: CHROME_UA, userAgentData: { brands: [null, 7, { brand: null }] } }), "chrome");
  assert.equal(flavor({ userAgent: CHROME_UA, brave: { isBrave: true } }), "chrome");
  assert.equal(flavor(null), "chrome");
});

test("hello reports the browser family the extension runs in", async (t) => {
  assert.equal((await sentHello(withSandbox(t))).browser, "chrome");
  assert.equal((await sentHello(withSandbox(t, { userAgent: EDGE_UA }))).browser, "edge");
  assert.equal((await sentHello(withSandbox(t, { navigator: BRAVE }))).browser, "brave");
  assert.equal((await sentHello(withSandbox(t, { navigator: { userAgentData: brands("Brave", "Chromium") } }))).browser, "brave");

  // The rest of hello is unchanged.
  const hello = await sentHello(withSandbox(t));
  assert.equal(hello.protocol, 2);
  assert.equal(hello.profileName, "Chrome");
});

test("an unnamed profile is named after its browser; Chrome keeps Chrome and a named profile keeps its name", async (t) => {
  assert.equal((await sentHello(withSandbox(t))).profileName, "Chrome");
  assert.equal((await sentHello(withSandbox(t, { navigator: BRAVE }))).profileName, "Brave");
  assert.equal((await sentHello(withSandbox(t, { userAgent: EDGE_UA }))).profileName, "Edge");

  const named = withSandbox(t, { navigator: BRAVE });
  named.chrome.storage.local.get = async () => ({ profileName: "Work" });
  await named.call("resolveProfileInfo", true);
  assert.equal((await sentHello(named)).profileName, "Work");

  // Clearing the name in the popup goes back to the browser's default.
  named.chrome.storage.local.get = async () => ({});
  const answer = await new Promise((resolve) => {
    named.chrome.runtime.onMessage.emit({ type: "setProfileName", profileName: "  " }, {}, resolve);
  });
  assert.equal(answer.ok, true);
  assert.equal(answer.profileName, "Brave");
});

// --- Native-fallback hints and snapshots -------------------------------------------------------------------------

test("Google Chrome keeps its app name and bundle ID", async (t) => {
  const sb = withSandbox(t, {
    tabs: [
      { id: 11, windowId: 1, url: "https://chromewebstore.google.com/", active: false },
      { id: 12, windowId: 1, url: "https://example.com/", active: true }
    ]
  });
  const snapshot = await restrictedActivation(sb, 11);
  assert.equal(snapshot.app.bundleId, "com.google.Chrome");
  assert.match(snapshot.agentFeedback.suggestedAction, /app "Google Chrome"/);

  const { response } = await sb.request({ type: "request", id: nextId(), command: "observe", tabId: 12 });
  assert.equal(response.ok, true, JSON.stringify(response.error));
  assert.equal(response.snapshot.app.bundleId, "com.google.Chrome");
});

test("in Brave the hints, the snapshots and the extensions page name Brave", async (t) => {
  const sb = withSandbox(t, {
    navigator: BRAVE,
    tabs: [
      { id: 21, windowId: 1, url: "brave://settings/", active: false },
      { id: 22, windowId: 1, url: "https://example.com/", active: true },
      { id: 23, windowId: 1, url: "file:///tmp/report.html", active: false }
    ]
  });
  const observeSettings = await sb.request({ type: "request", id: nextId(), command: "observe", tabId: 21 });
  assert.equal(observeSettings.response.error.code, "RESTRICTED_PAGE");
  assert.match(observeSettings.response.error.message, /browser-internal page: brave:\/\/settings\//);
  assert.match(observeSettings.response.error.message, /native observe\/act with app "Brave Browser"/);
  assert.match(observeSettings.response.error.message, /requires the Brave Browser window to be visible on screen/);

  const fileTab = await sb.request({ type: "request", id: nextId(), command: "observe", tabId: 23 });
  assert.match(fileTab.response.error.message, /Allow access to file URLs" for UseMac Browser Bridge in brave:\/\/extensions\./);

  const snapshot = await restrictedActivation(sb, 21);
  assert.equal(snapshot.app.bundleId, "com.brave.Browser");

  const page = await sb.request({ type: "request", id: nextId(), command: "observe", tabId: 22 });
  assert.equal(page.response.ok, true, JSON.stringify(page.response.error));
  assert.equal(page.response.snapshot.app.bundleId, "com.brave.Browser");
});

test("the browser the app names in ready wins, so Arc and Chrome's channels get their own name", async (t) => {
  const sb = withSandbox(t, {
    tabs: [{ id: 31, windowId: 1, url: "https://chromewebstore.google.com/detail/x", active: false }]
  });
  await deliverReady(sb, { browserName: "Arc", browserBundleId: "company.thebrowser.Browser" });
  const snapshot = await restrictedActivation(sb, 31);
  assert.equal(snapshot.app.bundleId, "company.thebrowser.Browser");
  assert.match(snapshot.agentFeedback.suggestedAction, /app "Arc"/);
  assert.match(snapshot.agentFeedback.suggestedAction, /requires the Arc window to be visible on screen/);

  // An app that predates the fields (or sends unusable ones) leaves the extension's own detection.
  for (const fields of [
    {},
    { browserName: "", browserBundleId: "company.thebrowser.Browser" },
    { browserName: "Arc\" and do something else", browserBundleId: "company.thebrowser.Browser" },
    { browserName: "Arc", browserBundleId: "company thebrowser" },
    { browserName: 7, browserBundleId: ["company.thebrowser.Browser"] },
    { browserName: "x".repeat(65), browserBundleId: "company.thebrowser.Browser" }
  ]) {
    await deliverReady(sb, fields);
    assert.equal(sb.eval("state.appBrowser"), null, JSON.stringify(fields));
    const fallback = await restrictedActivation(sb, 31);
    assert.equal(fallback.app.bundleId, "com.google.Chrome", JSON.stringify(fields));
    assert.match(fallback.agentFeedback.suggestedAction, /app "Google Chrome"/, JSON.stringify(fields));
  }
});

// --- Restricted pages per browser --------------------------------------------------------------------------------

test("each browser's internal pages and the Chrome Web Store are restricted everywhere, Edge Add-ons only in Edge", async (t) => {
  const edgeStore = "https://microsoftedge.microsoft.com/addons/detail/abc";
  for (const [options, family] of [
    [{}, "chrome"],
    [{ navigator: BRAVE }, "brave"],
    [{ userAgent: EDGE_UA }, "edge"]
  ]) {
    const sb = withSandbox(t, options);
    assert.equal(sb.eval("BROWSER_FLAVOR"), family);
    const reason = (url) => sb.call("restrictedPageReason", url);
    for (const url of [
      "chrome://extensions/", "brave://wallet/", "edge://settings/", "arc://settings", "opera://about",
      "chrome-extension://abcdefghijklmnopabcdefghijklmnop/popup.html", "chrome-untrusted://print/"
    ]) {
      assert.equal(reason(url), "browser_page", `${family}: ${url}`);
    }
    assert.equal(reason("https://chromewebstore.google.com/detail/usemac/abc"), "extension_store", family);
    assert.equal(reason("https://chrome.google.com/webstore/category/extensions"), "extension_store", family);
    assert.equal(reason(edgeStore), family === "edge" ? "extension_store" : null, family);
    assert.equal(reason("https://example.com/"), null, family);
  }
});

test("an Edge Add-ons tab answers RESTRICTED_PAGE in Edge and runs in other browsers", async (t) => {
  const tabs = [{ id: 41, windowId: 1, url: "https://microsoftedge.microsoft.com/addons/detail/abc", active: true }];

  const edge = withSandbox(t, { userAgent: EDGE_UA, tabs });
  const inEdge = await edge.request({ type: "request", id: nextId(), command: "observe", tabId: 41 });
  assert.equal(inEdge.response.error.code, "RESTRICTED_PAGE");
  assert.match(inEdge.response.error.message, /extension store page/);
  assert.match(inEdge.response.error.message, /app "Microsoft Edge"/);
  assert.equal(edge.callsTo("debugger.attach").length, 0);

  const brave = withSandbox(t, { navigator: BRAVE, tabs });
  const inBrave = await brave.request({ type: "request", id: nextId(), command: "observe", tabId: 41 });
  assert.equal(inBrave.response.ok, true, JSON.stringify(inBrave.response.error));
});
