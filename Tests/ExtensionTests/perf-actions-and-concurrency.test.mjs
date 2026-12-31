import test from "node:test";
import assert from "node:assert/strict";
import vm from "node:vm";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox } = require("./support/background-sandbox.cjs");
const { fakeJpeg, base64Size } = require("./support/fake-jpeg.cjs");

let reqSeq = 0;
const nextId = () => `perf-${++reqSeq}`;

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

// =================================================================================================
// 1. Parallel browser_open (narrowed openQueue), cached storage, single canReuseWorkTab, skip obs
// =================================================================================================

test("concurrent browser_open requests acquire tabs serially then load and observe in parallel", async (t) => {
  const inFlightNavs = new Set();
  let maxConcurrentNavs = 0;
  let releaseAllNavs;
  const barrierReached = new Promise((resolve) => {
    releaseAllNavs = resolve;
  });
  let navArrivals = 0;

  const sb = createBackgroundSandbox({
    tabs: [{ id: 1, windowId: 1, url: "https://example.com/", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: async (tabId, method, params) => {
      if (method === "Runtime.evaluate" && typeof params?.expression === "string" && params.expression.startsWith("location.replace(")) {
        inFlightNavs.add(tabId);
        maxConcurrentNavs = Math.max(maxConcurrentNavs, inFlightNavs.size);
        navArrivals += 1;
        if (navArrivals === 3) releaseAllNavs();
        await Promise.race([barrierReached, sleep(400)]);
        inFlightNavs.delete(tabId);
        return {};
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  const urls = ["https://a.example/page", "https://b.example/page", "https://c.example/page"];
  const results = await Promise.all(
    urls.map((url) => sb.request({ type: "request", id: nextId(), command: "open", url, stream: false }))
  );

  for (let i = 0; i < urls.length; i++) {
    assert.equal(results[i].response.ok, true, JSON.stringify(results[i].response.error));
    assert.equal(results[i].response.url, urls[i]);
  }
  assert.equal(new Set(results.map((r) => r.response.tabId)).size, 3, "each open gets a distinct tab");
  assert.equal(maxConcurrentNavs, 3, "all 3 navigations overlapped concurrently once openQueue released");
});

test("in-memory ownedTabIds and taskGroups caches eliminate repeated session storage reads, and canReuseWorkTab runs once", async (t) => {
  const PAGE = "https://chromewebstore.google.com/detail/usemac/abcdefghijklmnop";
  const sb = createBackgroundSandbox({
    tabs: [{ id: 10, windowId: 1, url: "https://user.example/", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  t.after(() => sb.dispose());

  let sessionGets = 0;
  const origSessionGet = sb.chrome.storage.session.get;
  sb.chrome.storage.session.get = async (key) => {
    sessionGets += 1;
    return origSessionGet(key);
  };
  const first = (await sb.request({ type: "request", id: nextId(), command: "open", url: PAGE, stream: false })).response;
  assert.equal(first.ok, true);
  const getsAfterFirst = sessionGets;

  sb.eval(`
    globalThis.__reuseChecks = 0;
    const __origCanReuse = canReuseWorkTab;
    canReuseWorkTab = async (...args) => {
      globalThis.__reuseChecks += 1;
      return __origCanReuse(...args);
    };
  `);

  // Reuse workTab -> canReuseWorkTab must run ONCE (1 downloads.search), not 3x!
  const downloadsBefore = sb.callsTo("downloads.search").length;
  const reused = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: PAGE + "?step=2",
    workTab: { tabId: first.tabId, url: PAGE },
    stream: false
  })).response;
  assert.equal(reused.ok, true);
  assert.equal(reused.tabId, first.tabId);
  assert.equal(sb.eval("globalThis.__reuseChecks"), 1, "canReuseWorkTab invoked once, not 3 times");
  assert.equal(sb.callsTo("downloads.search").length - downloadsBefore, 1, "downloads.search called once for reuse check");

  // Second new open should not hit chrome.storage.session.get for ownedTabIds or taskGroups again.
  const third = (await sb.request({ type: "request", id: nextId(), command: "open", url: PAGE + "?step=3", stream: false })).response;
  assert.equal(third.ok, true);
  assert.equal(sessionGets, getsAfterFirst, "ownedTabIds and taskGroups served from in-memory cache");
});

test("open skips redundant pre-step observeTab when steps have no autoDismissOverlays and no @bN elementId", async (t) => {
  const sb = createBackgroundSandbox({
    tabs: [{ id: 1, windowId: 1, url: "https://example.com/", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("buildFastSetValueBodyJs")) {
        return { result: { value: { found: true, handled: true, ok: true, mechanism: "cdp-virtual-paste", x: 50, y: 50 } } };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  sb.eval(`
    globalThis.__observeCalls = 0;
    const __origObserve = observeTab;
    observeTab = async (...args) => {
      globalThis.__observeCalls += 1;
      return __origObserve(...args);
    };
  `);

  // No autoDismissOverlays and no @bN elementId -> only 1 observeTab (after steps)!
  const res1 = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://app.example/form",
    stream: false,
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(res1.ok, true, JSON.stringify(res1.error));
  assert.equal(sb.eval("globalThis.__observeCalls"), 1, "skipped pre-step observeTab");

  // With explicit @b1 elementId -> must run pre-step observeTab so @b1 exists before step runs!
  sb.eval("globalThis.__observeCalls = 0;");
  const res2 = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://app.example/form2",
    stream: false,
    steps: [{ action: "click", elementId: "@b1", optional: true }]
  })).response;
  assert.equal(res2.ok, true);
  assert.equal(sb.eval("globalThis.__observeCalls"), 2, "kept pre-step observeTab for explicit @bN ref");
});

test("assertTabScriptable reuses pre-resolved tab object to avoid redundant chrome.tabs.get IPCs", async (t) => {
  const sb = createBackgroundSandbox({
    tabs: [{ id: 25, windowId: 1, url: "https://app.example/data", title: "Data", width: 1280, height: 800, active: false }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("devicePixelRatio")) {
        return { result: { value: { width: 1280, height: 800, scale: 1 } } };
      }
      if (method === "Page.captureScreenshot") {
        return { data: fakeJpeg(1280, 800) };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  await sb.call("ensureAttached", 25);
  await sb.call("resetIdleTimer", 25);
  await sleep(10);

  let getCount = 0;
  const origGet = sb.chrome.tabs.get;
  sb.chrome.tabs.get = async (id) => {
    getCount += 1;
    return origGet(id);
  };

  const preResolved = await origGet(25);

  // assertTabScriptable(tab) makes 0 tabs.get calls vs assertTabScriptable(tabId) making 1
  getCount = 0;
  await sb.call("assertTabScriptable", preResolved);
  assert.equal(getCount, 0, "passing resolved tab object skips chrome.tabs.get");
  await sb.call("assertTabScriptable", 25);
  assert.equal(getCount, 1, "passing tabId still fetches tab");

  // Hot handleExtractCommand & handleScreenshotCommand with preResolvedTab make 0 extra chrome.tabs.get calls!
  getCount = 0;
  const ext = await sb.call("handleExtractCommand", { id: nextId(), tabId: 25, mode: "console" }, preResolved);
  assert.equal(ext.ok, true);
  assert.equal(getCount, 0, `expected 0 extra tabs.get in handleExtractCommand, got ${getCount}`);

  getCount = 0;
  const shot = await sb.call("handleScreenshotCommand", { id: nextId(), tabId: 25 }, preResolved);
  assert.equal(shot.ok, true);
  assert.equal(getCount, 0, `expected 0 extra tabs.get in handleScreenshotCommand, got ${getCount}`);
});

// =================================================================================================
// 2. site_rules sync, tabs_snapshot push, Swift TargetRules parity, and 1-turn browser_open gating
// =================================================================================================

test("ready syncs siteRules, advertises site_rules + cdp_ax capabilities, and pushes tabs_snapshot", async (t) => {
  const sb = createBackgroundSandbox({
    tabs: [
      { id: 101, windowId: 1, url: "https://alpha.example/home", active: true, status: "complete" },
      { id: 102, windowId: 1, url: "https://beta.example/load", pendingUrl: "https://beta.example/dest", active: false, status: "loading" }
    ],
    windows: [{ id: 1, focused: true }]
  });
  t.after(() => sb.dispose());

  sb.markReady();
  await sb.call("sendHello");
  const hello = sb.sent.find((f) => f.type === "hello");
  assert.ok(hello.capabilities.includes("site_rules"));
  assert.ok(hello.capabilities.includes("cdp_ax"));

  // Simulate ready message carrying siteRules
  sb.eval(`
    state.authState = "authenticating";
    state.awaitingAuthResult = true;
    state.ws.onmessage({ data: JSON.stringify({
      type: "ready",
      siteRules: {
        mode: "deny",
        deniedSites: ["vault.example"],
        readOnlySites: ["docs.example"],
        askSites: ["bank.example"],
        allowedSites: []
      }
    }) });
  `);
  await sleep(10);

  const snapshotMsg = sb.sent.find((f) => f.type === "tabs_snapshot");
  assert.ok(snapshotMsg, "tabs_snapshot sent right after ready");
  assert.equal(snapshotMsg.lastTabId, null);
  assert.deepEqual(snapshotMsg.tabs, [
    { tabId: 101, url: "https://alpha.example/home", loading: false, active: true, usemac: false },
    { tabId: 102, url: "https://beta.example/dest", loading: true, active: false, usemac: false }
  ]);
  assert.equal(sb.call("evaluateSiteRule", "https://sub.vault.example/login"), "denied");
  assert.equal(sb.call("evaluateSiteRule", "https://www.docs.example/a"), "readOnly");
  assert.equal(sb.call("evaluateSiteRule", "https://bank.example/pay"), "ask");
  assert.equal(sb.call("evaluateSiteRule", "https://open.example/"), "allowed");

  // Live site_rules push updates rules immediately
  await sb.deliver({
    type: "site_rules",
    siteRules: { mode: "deny", deniedSites: ["new-blocked.example"], readOnlySites: [], askSites: [], allowedSites: [] }
  });
  assert.equal(sb.call("evaluateSiteRule", "https://vault.example/"), "allowed");
  assert.equal(sb.call("evaluateSiteRule", "https://new-blocked.example/"), "denied");
});

test("evaluateSiteRule matches Swift TargetRules.swift 100% identically (exact host, subdomains, ports, blobs, allow mode, precedence)", (t) => {
  const sb = createBackgroundSandbox();
  t.after(() => sb.dispose());

  const evalRule = (url, rules) => sb.call("evaluateSiteRule", url, rules);

  // Precedence: denied > readOnly > ask > allowed
  const overlap = {
    mode: "deny",
    deniedSites: ["shared.example"],
    readOnlySites: ["shared.example", "ro-ask.example"],
    askSites: ["shared.example", "ro-ask.example", "only-ask.example"],
    allowedSites: ["shared.example"]
  };
  assert.equal(evalRule("https://shared.example/", overlap), "denied");
  assert.equal(evalRule("https://ro-ask.example/", overlap), "readOnly");
  assert.equal(evalRule("https://only-ask.example/", overlap), "ask");
  assert.equal(evalRule("https://other.example/", overlap), "allowed");

  // Exact host (.example.com) vs domain + subdomain (example.com / *.example.com)
  const hostPatterns = {
    mode: "deny",
    deniedSites: [".exact.example", "*.wild.example", "base.example"],
    readOnlySites: ["localhost:8080", "https.port.example:443", "[::1]:9090"],
    askSites: [],
    allowedSites: []
  };
  assert.equal(evalRule("https://exact.example/p", hostPatterns), "denied");
  assert.equal(evalRule("https://www.exact.example/p", hostPatterns), "allowed", ".exact.example is exact host only");
  assert.equal(evalRule("https://wild.example/", hostPatterns), "denied");
  assert.equal(evalRule("https://sub.wild.example/", hostPatterns), "denied");
  assert.equal(evalRule("https://www.base.example/", hostPatterns), "denied");
  assert.equal(evalRule("https://notbase.example/", hostPatterns), "allowed");
  assert.equal(evalRule("http://localhost:8080/app", hostPatterns), "readOnly");
  assert.equal(evalRule("http://localhost:3000/app", hostPatterns), "allowed");
  assert.equal(evalRule("https://https.port.example/", hostPatterns), "readOnly", "implicit 443 matches :443");
  assert.equal(evalRule("http://https.port.example/", hostPatterns), "allowed", "http port 80 does not match :443");
  assert.equal(evalRule("http://[::1]:9090/test", hostPatterns), "readOnly");
  assert.equal(evalRule("blob:https://www.base.example/uuid-1", hostPatterns), "denied");
  assert.equal(evalRule("about:blank", hostPatterns), "allowed");
  assert.equal(evalRule("", hostPatterns), "allowed");

  // Allowlist mode: anything not in allowed/readOnly/ask (including hostless data:) is denied
  const allowMode = {
    mode: "allow",
    deniedSites: ["bad.allowed.example"],
    allowedSites: ["allowed.example"],
    readOnlySites: ["readonly.example"],
    askSites: ["ask.example"]
  };
  assert.equal(evalRule("https://www.allowed.example/", allowMode), "allowed");
  assert.equal(evalRule("https://bad.allowed.example/", allowMode), "denied");
  assert.equal(evalRule("https://readonly.example/", allowMode), "readOnly");
  assert.equal(evalRule("https://ask.example/", allowMode), "ask");
  assert.equal(evalRule("https://unlisted.example/", allowMode), "denied");
  assert.equal(evalRule("data:text/html,hi", allowMode), "denied");
  assert.equal(evalRule("about:blank", allowMode), "allowed");
});

test("browser_open gates inline steps, autoDismissOverlays, and emulation by synced siteRules (including redirects)", async (t) => {
  const sb = createBackgroundSandbox({
    tabs: [{ id: 1, windowId: 1, url: "https://example.com/", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  t.after(() => sb.dispose());
  const origGetTab = sb.chrome.tabs.get;
  sb.chrome.tabs.get = async (id) => {
    const live = sb.tabs.get(id);
    if (live && live.url === "https://redir.example/start") {
      live.url = "https://vault.example/login";
    }
    return origGetTab(id);
  };

  await sb.deliver({
    type: "site_rules",
    siteRules: {
      mode: "deny",
      deniedSites: ["vault.example"],
      readOnlySites: ["readonly.example"],
      askSites: ["ask.example"],
      allowedSites: []
    }
  });

  // 1) Allowed URL -> runs inline steps & emulation in ONE round-trip!
  const allowed = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://safe.example/app",
    stream: false,
    emulation: { colorScheme: "dark" },
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(allowed.ok, true, JSON.stringify(allowed.error));
  assert.equal(allowed.deferredMutationsForRule, undefined);
  assert.equal(allowed.actionResult?.success, true);
  assert.equal(allowed.actionResult?.stepResults?.length, 1);

  // 2) Redirect from allowed start URL -> denied destination: rolls back emulation, skips steps, sets deferredMutationsForRule: "denied"
  const redirected = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://redir.example/start",
    stream: false,
    emulation: { colorScheme: "dark" },
    autoDismissOverlays: true,
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(redirected.ok, true);
  assert.equal(redirected.url, "https://vault.example/login");
  assert.equal(redirected.deferredMutationsForRule, "denied");
  assert.equal(redirected.actionResult, null);
  assert.equal(redirected.snapshot, null);
  assert.equal(sb.eval(`state.tabSessions.get(${redirected.tabId})?.emulation`), null, "pre-applied emulation rolled back");

  // 3) readOnly destination -> skips inline mutations, preserves read-only snapshot, returns deferredMutationsForRule: "readOnly"
  const ro = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://readonly.example/report",
    stream: false,
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(ro.ok, true);
  assert.equal(ro.deferredMutationsForRule, "readOnly");
  assert.equal(ro.actionResult, null);
  assert.ok(ro.snapshot, "read-only snapshot still returned");

  // 4) ask destination -> skips inline mutations, preserves snapshot, returns deferredMutationsForRule: "ask"
  const askRes = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://ask.example/transfer",
    stream: false,
    autoDismissOverlays: true,
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(askRes.ok, true);
  assert.equal(askRes.deferredMutationsForRule, "ask");
  assert.equal(askRes.actionResult, null);
  assert.ok(askRes.snapshot, "snapshot returned for Ask approval flow");
});

test("tabs_snapshot includes lastTabId and per-tab usemac ownership matching handleTabsCommand", async (t) => {
  const sb = createBackgroundSandbox({
    tabs: [
      { id: 201, windowId: 1, url: "https://personal.example/", active: true, status: "complete" },
      { id: 202, windowId: 1, url: "https://work.example/", active: false, status: "complete" },
      { id: 203, windowId: 1, url: "https://legacy-group.example/", active: false, status: "complete", groupId: 700, pendingUrl: "https://legacy-group.example/next" }
    ],
    groups: [{ id: 700, windowId: 1, title: "UseMac", color: "blue" }],
    windows: [{ id: 1, focused: true }],
    session: {
      usemacGroupIdsByWindow: { "1": 700 }
    }
  });
  t.after(() => sb.dispose());

  sb.markReady();
  sb.eval(`
    state.lastTabId = 202;
    state.authState = "authenticating";
    state.awaitingAuthResult = true;
    state.ws.onmessage({ data: JSON.stringify({
      type: "ready",
      ownedTabIds: [202]
    }) });
  `);
  await sleep(15);

  const snapshotMsg = sb.sent.find((f) => f.type === "tabs_snapshot");
  assert.ok(snapshotMsg, "tabs_snapshot emitted after ready");
  assert.equal(snapshotMsg.lastTabId, 202, "carries state.lastTabId");
  assert.deepEqual(snapshotMsg.tabs, [
    { tabId: 201, url: "https://personal.example/", loading: false, active: true, usemac: false },
    { tabId: 202, url: "https://work.example/", loading: false, active: false, usemac: true },
    { tabId: 203, url: "https://legacy-group.example/next", loading: true, active: false, usemac: true }
  ]);
});

test("browser_open inspects pendingUrl, combines preNavRule, and conservatively defers inline mutations while still loading or on about:blank", async (t) => {
  const sb = createBackgroundSandbox({
    tabs: [{ id: 1, windowId: 1, url: "https://example.com/", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  t.after(() => sb.dispose());

  // Override waitForTabLoad in this test to simulate a timed-out navigation leaving tab in various pending/loading states.
  sb.eval(`
    globalThis.__openNavOverride = null;
    waitForTabLoad = async (tabId) => {
      const live = await chrome.tabs.get(tabId);
      return globalThis.__openNavOverride ? { ...live, ...globalThis.__openNavOverride } : live;
    };
  `);

  await sb.deliver({
    type: "site_rules",
    siteRules: {
      mode: "deny",
      deniedSites: ["vault.example"],
      readOnlySites: ["readonly.example"],
      askSites: [],
      allowedSites: []
    }
  });

  // 1) Timed out on about:blank with pendingUrl pointing to a denied site -> blocks with deferredMutationsForRule: "denied" and rolls back emulation
  sb.eval(`globalThis.__openNavOverride = { url: "about:blank", pendingUrl: "https://vault.example/login", status: "loading" };`);
  const pendingDenied = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://redir.example/start",
    stream: false,
    emulation: { colorScheme: "dark" },
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(pendingDenied.ok, true);
  assert.equal(pendingDenied.url, "https://vault.example/login");
  assert.equal(pendingDenied.deferredMutationsForRule, "denied");
  assert.equal(pendingDenied.actionResult, null);
  assert.equal(pendingDenied.snapshot, null);
  assert.equal(sb.eval(`state.tabSessions.get(${pendingDenied.tabId})?.emulation`), null, "emulation rolled back on pendingUrl denied");

  // 2) Timed out with pendingUrl pointing to a readOnly site -> defers mutations with deferredMutationsForRule: "readOnly" and reports pendingUrl
  sb.eval(`globalThis.__openNavOverride = { url: "https://redir.example/start", pendingUrl: "https://readonly.example/doc", status: "loading" };`);
  const pendingRo = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://redir.example/start",
    stream: false,
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(pendingRo.ok, true);
  assert.equal(pendingRo.url, "https://readonly.example/doc");
  assert.equal(pendingRo.deferredMutationsForRule, "readOnly");
  assert.equal(pendingRo.actionResult, null);
  assert.ok(pendingRo.snapshot, "readOnly snapshot still captured");

  // 3) Allowed targetUrl still on about:blank (no pendingUrl) while deniedSites are active -> defers inline mutations conservatively ("loading")
  sb.eval(`globalThis.__openNavOverride = { url: "about:blank", pendingUrl: undefined, status: "loading" };`);
  const unresolvedBlank = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://redir.example/slow",
    stream: false,
    emulation: { colorScheme: "dark" },
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(unresolvedBlank.ok, true);
  assert.equal(unresolvedBlank.deferredMutationsForRule, "loading");
  assert.equal(unresolvedBlank.actionResult, null);
  assert.equal(sb.eval(`state.tabSessions.get(${unresolvedBlank.tabId})?.emulation`), null, "emulation rolled back while unresolved");

  // 4) preNavRule ("ask") combined with about:blank -> preserves "ask" instead of treating about:blank as "allowed"
  await sb.deliver({
    type: "site_rules",
    siteRules: {
      mode: "deny",
      deniedSites: ["vault.example"],
      readOnlySites: [],
      askSites: ["bank.example"],
      allowedSites: []
    }
  });
  sb.eval(`globalThis.__openNavOverride = { url: "about:blank", pendingUrl: undefined, status: "complete" };`);
  const preNavAsk = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://bank.example/transfer",
    stream: false,
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(preNavAsk.ok, true);
  assert.equal(preNavAsk.deferredMutationsForRule, "ask");
  assert.equal(preNavAsk.actionResult, null);

  // 5) Allowed targetUrl still status: "loading" when askSites are configured -> conservatively defers with "ask" so Swift validates Ask approval
  sb.eval(`globalThis.__openNavOverride = { url: "https://redir.example/slow", pendingUrl: undefined, status: "loading" };`);
  const loadingWithAsk = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    url: "https://redir.example/slow",
    stream: false,
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(loadingWithAsk.ok, true);
  assert.equal(loadingWithAsk.deferredMutationsForRule, "ask");
  assert.equal(loadingWithAsk.actionResult, null);
});

// =================================================================================================
// 3. Gated synthesizeDomTarget, backendNodeId resolution, merged click evals, 1-eval setValue,
//    batched fillForm, instant HTML5 drag, deferred settle, compound extract step
// =================================================================================================

test("synthesizeDomTargetInFrame is skipped by default and runs only when captureSemanticTargets is true", async (t) => {
  const TAB = 41;
  const evalExprs = [];
  const el = {
    localName: "button",
    tagName: "BUTTON",
    id: "submit-btn",
    isConnected: true,
    attributes: new Map([["data-usemac-id", "@b1"], ["aria-label", "Submit"]]),
    getAttribute(k) { return this.attributes.get(k) ?? null; },
    getBoundingClientRect: () => ({ left: 40, top: 40, width: 100, height: 32, right: 140, bottom: 72 }),
    getClientRects: () => [{ left: 40, top: 40, width: 100, height: 32 }],
    scrollIntoView() {}
  };
  const ctx = vm.createContext({
    document: {
      querySelector: (s) => s.includes("@b1") ? el : null,
      querySelectorAll: () => [el],
      documentElement: {}
    },
    window: { innerWidth: 1280, innerHeight: 800, getComputedStyle: () => ({ display: "block", visibility: "visible", opacity: "1" }) }
  });
  ctx.window.document = ctx.document;

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example/", active: false }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate") {
        evalExprs.push(String(params?.expression || ""));
        return { result: { value: vm.runInContext(params.expression, ctx) } };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  // Default act -> ZERO synthesizeDomTarget evals!
  const normal = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [{ action: "scrollIntoView", elementId: "@b1" }]
  })).response;
  assert.equal(normal.ok, true);
  assert.equal(normal.actionResult.stepResults[0].resolvedSemanticTarget, undefined);
  assert.equal(evalExprs.filter((e) => e.includes("function synthesizeDomTarget")).length, 0, "no synthesizeDomTarget eval by default");

  // Explicit captureSemanticTargets: true -> runs synthesizeDomTarget!
  evalExprs.length = 0;
  const captured = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    captureSemanticTargets: true,
    steps: [{ action: "scrollIntoView", elementId: "@b1" }]
  })).response;
  assert.equal(captured.ok, true);
  assert.equal(captured.actionResult.stepResults[0].resolvedSemanticTarget?.selector, "#submit-btn");
  assert.equal(evalExprs.filter((e) => e.includes("function synthesizeDomTarget")).length, 1);
});

test("backendNodeId fast target resolution uses DOM.getContentQuads and DOM.resolveNode without findByUsemacId", async (t) => {
  const TAB = 42;
  const cdpCalls = [];
  let offscreenScrolled = false;
  let resolvedValue = "";
  const inputEvents = [];
  const fakeButton = {
    localName: "button",
    tagName: "BUTTON",
    getAttribute: () => null,
    closest: () => null,
    contains: (x) => x === fakeButton,
    getBoundingClientRect: () => ({ left: 100, top: 80, width: 120, height: 40, right: 220, bottom: 120 })
  };
  const fakeInput = {
    localName: "input",
    tagName: "INPUT",
    type: "text",
    disabled: false,
    readOnly: false,
    get value() { return resolvedValue; },
    set value(v) { resolvedValue = String(v); },
    focus() {},
    dispatchEvent(e) { inputEvents.push(e.type); },
    getBoundingClientRect: () => ({ left: 100, top: 160, width: 200, height: 32, right: 300, bottom: 192 })
  };
  const ctx = vm.createContext({
    document: {
      elementFromPoint: () => fakeButton,
      activeElement: null,
      documentElement: {},
      title: "Fast"
    },
    location: { href: "https://app.example/fast" },
    Event: class { constructor(type) { this.type = type; } },
    HTMLInputElement: class {},
    HTMLTextAreaElement: class {},
    HTMLSelectElement: class {},
    innerWidth: 1280,
    innerHeight: 800,
    scrollX: 0,
    scrollY: 0,
    addEventListener: () => {},
    removeEventListener: () => {},
    setTimeout,
    clearTimeout
  });
  ctx.window = ctx;

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example/fast", active: false }],
    cdp: (tabId, method, params) => {
      cdpCalls.push({ method, params });
      if (method === "DOM.getContentQuads") {
        if (params.backendNodeId === 501) {
          return { quads: [[100, 80, 220, 80, 220, 120, 100, 120]] };
        }
        if (params.backendNodeId === 502) {
          return offscreenScrolled
            ? { quads: [[50, 200, 150, 200, 150, 240, 50, 240]] }
            : { quads: [[50, 1800, 150, 1800, 150, 1840, 50, 1840]] };
        }
      }
      if (method === "DOM.scrollIntoViewIfNeeded" && params.backendNodeId === 502) {
        offscreenScrolled = true;
        return {};
      }
      if (method === "DOM.resolveNode") {
        if (params.backendNodeId === 501) return { object: { objectId: "obj-btn" } };
        if (params.backendNodeId === 503) return { object: { objectId: "obj-inp" } };
      }
      if (method === "Runtime.callFunctionOn") {
        const fn = vm.runInContext(`(${params.functionDeclaration})`, ctx);
        const receiver = params.objectId === "obj-btn" ? fakeButton : fakeInput;
        const args = (params.arguments || []).map((a) => a.value);
        return { result: { value: fn.apply(receiver, args) } };
      }
      if (method === "Runtime.evaluate") {
        return { result: { value: vm.runInContext(params.expression, ctx) } };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  await sb.call("ensureAttached", TAB);
  sb.eval(`
    const s = getOrCreateTabSession(${TAB});
    s.elementBackendNodes = new Map([
      ["@b10", { backendNodeId: 501, frameId: "top", targetId: "t1", sessionId: null }],
      ["@b11", { backendNodeId: 502, frameId: "top", targetId: "t1", sessionId: null }],
      ["@b12", { backendNodeId: 503, frameId: "top", targetId: "t1", sessionId: null }]
    ]);
  `);

  cdpCalls.length = 0;
  // 1) Onscreen click via backendNodeId: DOM.getContentQuads without scrollIntoViewIfNeeded or findByUsemacId!
  const clickRes = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [{ action: "click", elementId: "@b10" }]
  })).response;
  assert.equal(clickRes.ok, true, JSON.stringify(clickRes));
  assert.equal(clickRes.actionResult.success, true);
  assert.ok(cdpCalls.some((c) => c.method === "DOM.getContentQuads" && c.params.backendNodeId === 501));
  assert.equal(cdpCalls.some((c) => c.method === "DOM.scrollIntoViewIfNeeded"), false, "onscreen backendNodeId skips scroll");
  assert.equal(cdpCalls.some((c) => c.method === "Runtime.evaluate" && String(c.params?.expression).includes("findByUsemacId")), false);

  // 2) Offscreen scrollIntoView via backendNodeId calls DOM.scrollIntoViewIfNeeded once!
  cdpCalls.length = 0;
  const scrollRes = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [{ action: "scrollIntoView", elementId: "@b11" }]
  })).response;
  assert.equal(scrollRes.actionResult.success, true);
  assert.equal(offscreenScrolled, true);
  assert.ok(cdpCalls.some((c) => c.method === "DOM.scrollIntoViewIfNeeded" && c.params.backendNodeId === 502));

  // 3) setValue via backendNodeId uses DOM.resolveNode + Runtime.callFunctionOn (zero Input.insertText!)
  cdpCalls.length = 0;
  const setRes = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [{ action: "setValue", elementId: "@b12", text: "Hello CDP" }]
  })).response;
  assert.equal(setRes.actionResult.success, true, JSON.stringify(setRes.actionResult));
  assert.equal(resolvedValue, "Hello CDP");
  assert.deepEqual(inputEvents, ["input", "change"]);
  assert.equal(cdpCalls.some((c) => c.method === "Input.insertText"), false);
  assert.equal(cdpCalls.some((c) => c.method === "Input.dispatchMouseEvent"), false);
});

test("onscreen click merges refresh+probe and post-rAF+probe read, skips pre-click rAF, and supports deferred settle", async (t) => {
  const TAB = 43;
  const evals = [];
  const el = {
    localName: "button",
    tagName: "BUTTON",
    isConnected: true,
    getAttribute: () => null,
    closest: () => null,
    contains: (x) => x === el,
    matches: (s) => s.includes("button"),
    getBoundingClientRect: () => ({ left: 100, top: 100, width: 80, height: 32, right: 180, bottom: 132 }),
    scrollIntoView() { throw new Error("should not scroll an onscreen element"); }
  };
  const ctx = vm.createContext({
    document: {
      querySelector: (s) => s === "#btn" ? el : null,
      elementFromPoint: () => el,
      activeElement: null,
      documentElement: {},
      title: "Click",
      visibilityState: "visible"
    },
    location: { href: "https://app.example/click" },
    innerWidth: 1280,
    innerHeight: 800,
    scrollX: 0,
    scrollY: 0,
    addEventListener: () => {},
    removeEventListener: () => {},
    requestAnimationFrame: (cb) => cb(),
    setTimeout,
    clearTimeout
  });
  ctx.window = ctx;

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example/click", active: false }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate") {
        evals.push({ expr: String(params?.expression || ""), awaitPromise: Boolean(params?.awaitPromise) });
        return Promise.resolve(vm.runInContext(params.expression, ctx)).then((value) => ({ result: { value } }));
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());
  await sb.call("ensureAttached", TAB);
  await sb.call("ensureStreaming", TAB);
  evals.length = 0;

  // Single click on onscreen button:
  // 1) resolveTarget (no scrollIntoView -> scrolled: false)
  // 2) merged refreshAndInstallClickProbe (1 eval, NOT 2!)
  // 3) merged post-click rAF + probe read (1 awaitPromise eval with waitMs=40, NOT 2!)
  // ZERO pre-click waitForAnimationFrames!
  const single = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [{ action: "click", selector: "#btn" }]
  })).response;
  assert.equal(single.actionResult.success, true, JSON.stringify(single.actionResult));
  assert.equal(evals.length, 3, `expected exactly 3 Runtime.evaluate calls (resolve + merged refresh/install + merged rAF/read), got ${evals.length}`);
  assert.ok(evals[1].expr.includes("installClickProbe"), "eval #2 merges hit-test + probe install");
  assert.ok(evals[2].expr.startsWith('globalThis["__usemacClickProbe_') && evals[2].expr.includes("(40)"), "eval #3 merges rAF + probe read");
  assert.equal(evals[2].awaitPromise, true);

  // Batch [click, pressKey]: step 0 auto-defers settle (calls probe with (0), awaitPromise: false), then flushes once at end!
  evals.length = 0;
  const batch = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [{ action: "click", selector: "#btn" }, { action: "pressKey", key: "Enter" }]
  })).response;
  assert.equal(batch.actionResult.success, true);
  const probeRead = evals.find((e) => e.expr.startsWith('globalThis["__usemacClickProbe_'));
  assert.ok(probeRead && probeRead.expr.includes("(0)"), `deferred intermediate click should read probe with (0), got ${probeRead?.expr}`);
  assert.equal(probeRead.awaitPromise, false);

  // Explicit request-level deferSettle: false disables auto-deferring even on [click, pressKey]!
  evals.length = 0;
  const noDeferBatch = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    deferSettle: false,
    steps: [{ action: "click", selector: "#btn" }, { action: "pressKey", key: "Enter" }]
  })).response;
  assert.equal(noDeferBatch.actionResult.success, true);
  const noDeferProbe = evals.find((e) => e.expr.startsWith('globalThis["__usemacClickProbe_'));
  assert.ok(noDeferProbe && noDeferProbe.expr.includes("(40)"), `deferSettle: false should settle click with (40), got ${noDeferProbe?.expr}`);
  assert.equal(noDeferProbe.awaitPromise, true);

  // Explicit request-level deferSettle: true enables deferred settle even on a standalone [click]!
  evals.length = 0;
  const forceDeferSingle = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    deferSettle: true,
    steps: [{ action: "click", selector: "#btn" }]
  })).response;
  assert.equal(forceDeferSingle.actionResult.success, true);
  const forceDeferProbe = evals.find((e) => e.expr.startsWith('globalThis["__usemacClickProbe_'));
  assert.ok(forceDeferProbe && forceDeferProbe.expr.includes("(0)"), `deferSettle: true should defer click probe with (0), got ${forceDeferProbe?.expr}`);
  assert.equal(forceDeferProbe.awaitPromise, false);

  // browser_open forwards req.deferSettle into runActionStepsPipeline as well!
  evals.length = 0;
  const openNoDefer = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    tabId: TAB,
    url: "https://app.example/click",
    stream: false,
    observationMode: "none",
    deferSettle: false,
    steps: [{ action: "click", selector: "#btn" }, { action: "pressKey", key: "Enter" }]
  })).response;
  assert.equal(openNoDefer.ok, true, JSON.stringify(openNoDefer.error));
  const openNoDeferProbe = evals.find((e) => e.expr.startsWith('globalThis["__usemacClickProbe_'));
  assert.ok(openNoDeferProbe && openNoDeferProbe.expr.includes("(40)"), `open deferSettle: false should settle with (40), got ${openNoDeferProbe?.expr}`);
  assert.equal(openNoDeferProbe.awaitPromise, true);

  evals.length = 0;
  const openForceDefer = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    tabId: TAB,
    url: "https://app.example/click",
    stream: false,
    observationMode: "none",
    deferSettle: true,
    steps: [{ action: "click", selector: "#btn" }]
  })).response;
  assert.equal(openForceDefer.ok, true, JSON.stringify(openForceDefer.error));
  const openForceDeferProbe = evals.find((e) => e.expr.startsWith('globalThis["__usemacClickProbe_'));
  assert.ok(openForceDeferProbe && openForceDeferProbe.expr.includes("(0)"), `open deferSettle: true should defer with (0), got ${openForceDeferProbe?.expr}`);
  assert.equal(openForceDeferProbe.awaitPromise, false);
});

test("fast 1-eval setValue uses virtual paste without CDP mouse/insertText, and batched fillForm fills 4 fields in 1 eval", async (t) => {
  const TAB = 44;
  let evalCount = 0;
  const inputCdpCalls = [];

  class FakeEl {
    constructor(tag, opts = {}) {
      this.tagName = tag.toUpperCase();
      this.type = opts.type || (this.tagName === "INPUT" ? "text" : "");
      this.id = opts.id || "";
      this.isConnected = true;
      this.value = opts.value || "";
      this.checked = Boolean(opts.checked);
      this.options = opts.options || [];
      this.events = [];
      this.attrs = new Map(Object.entries(opts.attrs || {}));
      if (opts.placeholder) this.attrs.set("placeholder", opts.placeholder);
      if (opts.ariaLabel) this.attrs.set("aria-label", opts.ariaLabel);
    }
    getAttribute(k) { return this.attrs.get(k) ?? null; }
    getBoundingClientRect() { return { left: 20, top: 20, width: 160, height: 30, right: 180, bottom: 50 }; }
    focus() { ctx.document.activeElement = this; }
    select() {}
    click() { if (this.type === "checkbox") this.checked = !this.checked; }
    dispatchEvent(e) { this.events.push(e.type); }
    scrollIntoView() {}
    get innerText() { return ""; }
    get textContent() { return ""; }
  }

  const f1 = new FakeEl("input", { id: "first", placeholder: "First Name" });
  const f2 = new FakeEl("textarea", { id: "bio", placeholder: "Bio" });
  const f3 = new FakeEl("select", {
    id: "role",
    ariaLabel: "Role",
    options: [{ value: "eng", text: "Engineer" }, { value: "pm", text: "Product Manager" }]
  });
  const f4 = new FakeEl("input", { id: "news", type: "checkbox", ariaLabel: "Newsletter" });
  const allEls = [f1, f2, f3, f4];

  const ctx = vm.createContext({
    document: {
      activeElement: null,
      execCommand: (cmd, _ui, val) => {
        if (cmd === "insertText" && ctx.document.activeElement) {
          ctx.document.activeElement.value = val;
          ctx.document.activeElement.dispatchEvent({ type: "input" });
          return true;
        }
        return false;
      },
      querySelector: (sel) => {
        const m = /^#([a-zA-Z0-9_-]+)$/.exec(sel);
        return m ? allEls.find((e) => e.id === m[1]) || null : null;
      },
      querySelectorAll: (sel) => {
        if (sel === "*") return allEls;
        if (sel.includes("input")) return allEls;
        return [];
      }
    },
    Event: class { constructor(type) { this.type = type; } },
    HTMLInputElement: class {},
    HTMLTextAreaElement: class {},
    HTMLSelectElement: class {},
    getComputedStyle: () => ({ display: "block", visibility: "visible", opacity: "1" }),
    innerWidth: 1280,
    innerHeight: 800,
    Map,
    Set,
    WeakMap,
    WeakRef
  });
  ctx.window = ctx;

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example/profile", active: false }],
    cdp: (tabId, method, params) => {
      if (method.startsWith("Input.")) inputCdpCalls.push(method);
      if (method === "Runtime.evaluate") {
        evalCount += 1;
        return { result: { value: vm.runInContext(params.expression, ctx) } };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());
  await sb.call("ensureAttached", TAB);
  await sb.call("ensureStreaming", TAB);

  // 1) Fast 1-eval setValue: 1 Runtime.evaluate, 0 CDP mouse/insertText!
  evalCount = 0;
  inputCdpCalls.length = 0;
  const setRes = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [{ action: "setValue", selector: "#first", text: "Grace Hopper" }]
  })).response;
  assert.equal(setRes.actionResult.success, true, JSON.stringify(setRes.actionResult));
  assert.equal(setRes.actionResult.stepResults[0].mechanism, "cdp-virtual-paste");
  assert.equal(f1.value, "Grace Hopper");
  assert.equal(evalCount, 1, `expected 1 Runtime.evaluate for setValue, got ${evalCount}`);
  assert.deepEqual(inputCdpCalls, [], "zero CDP mouse/insertText calls for standard input setValue");

  // 2) Batched fillForm: 4 fields in same frame execute in 1 fill eval (+ 1 validation eval + 1 rAF settle)!
  evalCount = 0;
  const fillRes = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [{
      action: "fillForm",
      fields: [
        { label: "First Name", value: "Ada Lovelace" },
        { label: "Bio", value: "First programmer" },
        { label: "Role", value: "Engineer" },
        { label: "Newsletter", checked: true }
      ]
    }]
  })).response;
  assert.equal(fillRes.actionResult.success, true, JSON.stringify(fillRes.actionResult));
  assert.equal(f1.value, "Ada Lovelace");
  assert.equal(f2.value, "First programmer");
  assert.equal(f3.value, "eng");
  assert.equal(f4.checked, true);
  // 1 batched fill eval + 1 rAF + 1 validation eval = 3 total (previously 4 separate field evals + rAF + validation = 6!)
  assert.equal(evalCount, 3, `expected 3 evals total for 4-field batched fillForm, got ${evalCount}`);
});

test("HTML5 drag skips the 8-step sleep loop and finishes immediately", async (t) => {
  const TAB = 45;
  class Ev { constructor(type, opts) { Object.assign(this, { type }, opts); } }
  const makeEl = (x, y, draggable = false) => ({
    tagName: "DIV",
    isConnected: true,
    draggable,
    getAttribute: () => null,
    getBoundingClientRect: () => ({ left: x, top: y, width: 40, height: 20, right: x + 40, bottom: y + 20 }),
    closest: () => null,
    scrollIntoView() {},
    dispatchEvent() {}
  });
  const src = makeEl(10, 10, true);
  const dst = makeEl(200, 200, false);
  const frame = vm.createContext({
    document: { querySelector: (s) => s === "#src" ? src : s === "#dst" ? dst : null, querySelectorAll: () => [] },
    PointerEvent: Ev,
    MouseEvent: Ev,
    DragEvent: Ev,
    DataTransfer: class {}
  });
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example/drag", active: false }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate" && (params.expression.includes("queryOneDeep") || params.expression.includes("inspectOrDispatchDOMDrag"))) {
        return { result: { value: vm.runInContext(params.expression, frame) } };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  const start = performance.now();
  const res = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [{ action: "drag", selector: "#src", toSelector: "#dst", durationMs: 400 }]
  })).response;
  const elapsed = performance.now() - start;
  assert.equal(res.actionResult.success, true, JSON.stringify(res.actionResult));
  assert.equal(res.actionResult.stepResults[0].mechanism, "dom-html5-drag");
  assert.ok(elapsed < 120, `HTML5 drag took ${elapsed.toFixed(1)}ms instead of skipping 400ms sleep loop`);
});

test("compound extract step runs inside act batches and rejects eval mode", async (t) => {
  const TAB = 46;
  const ctx = vm.createContext({
    document: {
      querySelector: () => ({ innerText: "Order #9921 Confirmed\nTotal: $149.00" }),
      querySelectorAll: () => [],
      body: { innerText: "Order #9921 Confirmed\nTotal: $149.00" }
    }
  });
  ctx.window = ctx;

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://shop.example/done", active: false }],
    cdp: (tabId, method, params) => {
      if (method === "Network.getResponseBody" && params.requestId === "net-1") {
        return { body: JSON.stringify({ orderId: 9921, status: "paid" }) };
      }
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("root.innerText")) {
        return { result: { value: vm.runInContext(params.expression, ctx) } };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  await sb.call("ensureAttached", TAB);
  sb.debuggerEvent(TAB, "Network.requestWillBeSent", { requestId: "net-1", type: "Fetch", request: { url: "https://shop.example/api/order", method: "GET" } });
  sb.debuggerEvent(TAB, "Network.responseReceived", {
    requestId: "net-1", type: "Fetch", response: { url: "https://shop.example/api/order", status: 200, mimeType: "application/json" }
  });
  sb.debuggerEvent(TAB, "Network.loadingFinished", { requestId: "net-1" });

  const batch = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [
      { action: "wait", durationMs: 1 },
      { action: "extract", mode: "text" },
      { action: "extract", mode: "network", urlFilter: "/api/order" }
    ]
  })).response;
  assert.equal(batch.ok, true, JSON.stringify(batch.error));
  assert.equal(batch.actionResult.success, true, JSON.stringify(batch.actionResult));
  assert.equal(batch.actionResult.stepResults[1].mechanism, "cdp-extract (text)");
  assert.match(batch.actionResult.stepResults[1].message, /Order #9921 Confirmed/);
  assert.match(batch.actionResult.stepResults[1].extractResult.text, /Total: \$149\.00/);
  assert.equal(batch.actionResult.stepResults[2].mechanism, "cdp-extract (network)");
  assert.equal(JSON.parse(batch.actionResult.stepResults[2].extractResult.jsonResult)[0].body.orderId, 9921);

  // eval inside act batch is refused with INVALID_ARGUMENT so Ask/autonomous governance is never bypassed!
  const rejected = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    returnObservation: false,
    steps: [{ action: "extract", mode: "eval", expression: "1+1" }]
  })).response;
  assert.equal(rejected.actionResult.success, false);
  assert.equal(rejected.actionResult.stepResults[0].errorCode, "INVALID_ARGUMENT");
});

// =================================================================================================
// 4. One-shot Page.startScreencast, CDP clip.scale zero-SW-transcode, and parallel extract
// =================================================================================================

test("visible viewport screenshot uses one-shot Page.startScreencast and aborts immediately when hidden", async (t) => {
  const TAB = 51;
  let visibilityHidden = false;
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example/vis", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("devicePixelRatio")) {
        return { result: { value: { width: 1440, height: 900, scale: 2 } } };
      }
      if (method === "Page.startScreencast") {
        if (visibilityHidden) {
          queueMicrotask(() => sb.debuggerEvent(tabId, "Page.screencastVisibilityChanged", { visible: false }));
        } else {
          queueMicrotask(() => sb.debuggerEvent(tabId, "Page.screencastFrame", {
            data: fakeJpeg(1280, 800),
            sessionId: 9
          }));
        }
        return {};
      }
      if (method === "Page.captureScreenshot") {
        return { data: fakeJpeg(1280, 800) };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  // 1) Visible non-streaming tab -> 1-shot Page.startScreencast returns frame with 0 Page.captureScreenshot calls!
  const fastShot = (await sb.request({ type: "request", id: nextId(), command: "screenshot", tabId: TAB })).response;
  assert.equal(fastShot.ok, true, JSON.stringify(fastShot.error));
  assert.deepEqual([fastShot.screenshotWidth, fastShot.screenshotHeight], [1280, 800]);
  assert.equal(sb.callsTo("debugger.sendCommand").filter((c) => c.args[1] === "Page.captureScreenshot").length, 0);
  assert.ok(sb.callsTo("debugger.sendCommand").some((c) => c.args[1] === "Page.screencastFrameAck" && c.args[2].sessionId === 9));
  assert.ok(sb.callsTo("debugger.sendCommand").some((c) => c.args[1] === "Page.stopScreencast"));

  // 2) Occluded tab emitting screencastVisibilityChanged { visible: false } aborts immediately and falls back to captureScreenshot!
  visibilityHidden = true;
  const t0 = performance.now();
  const fallbackShot = (await sb.request({ type: "request", id: nextId(), command: "screenshot", tabId: TAB })).response;
  const elapsed = performance.now() - t0;
  assert.equal(fallbackShot.ok, true);
  assert.ok(elapsed < 80, `visibility-hidden abort took ${elapsed.toFixed(1)}ms instead of aborting immediately`);
  assert.equal(sb.callsTo("debugger.sendCommand").filter((c) => c.args[1] === "Page.captureScreenshot").length, 1);
});

test("Retina Page.captureScreenshot uses optimizeForSpeed + CDP clip.scale to avoid SW OffscreenCanvas transcode", async (t) => {
  const TAB = 52;
  const captureParamsSeen = [];
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example/retina", active: false }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("devicePixelRatio")) {
        return { result: { value: { width: 1728, height: 1004, scale: 2 } } };
      }
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("window.scrollX")) {
        return { result: { value: { x: 0, y: 320 } } };
      }
      if (method === "Page.captureScreenshot") {
        captureParamsSeen.push(params);
        const clip = params.clip;
        const w = clip ? Math.round(clip.width * (clip.scale || 1) * 2) : 3456;
        const h = clip ? Math.round(clip.height * (clip.scale || 1) * 2) : 2008;
        return { data: fakeJpeg(w, h) };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  const shot = (await sb.request({
    type: "request",
    id: nextId(),
    command: "screenshot",
    tabId: TAB,
    viewportWidth: 1024,
    viewportHeight: 768
  })).response;

  assert.equal(shot.ok, true, JSON.stringify(shot.error));
  assert.equal(captureParamsSeen.length, 1);
  assert.equal(captureParamsSeen[0].optimizeForSpeed, true);
  assert.equal(captureParamsSeen[0].clip.y, 320, "clip respects current scrollY");
  assert.equal(captureParamsSeen[0].clip.width, 1728);
  assert.equal(captureParamsSeen[0].clip.height, 1004);
  assert.ok(captureParamsSeen[0].clip.scale < 0.5 && captureParamsSeen[0].clip.scale > 0.2);
  assert.deepEqual([shot.screenshotWidth, shot.screenshotHeight], [1024, 595]);
  assert.deepEqual(base64Size(shot.screenshotBase64), { width: 1024, height: 595 });
  assert.deepEqual(sb.canvasDraws, [], "ZERO SW OffscreenCanvas transcodes when CDP clip.scale satisfies fitBox");
});

test("extractNetworkResponses fetches bodies concurrently (cap 8) and multi-frame auto extract runs in parallel", async (t) => {
  const TAB = 53;
  let inFlightBodies = 0;
  let maxConcurrentBodies = 0;
  let inFlightFrameEvals = 0;
  let maxConcurrentFrameEvals = 0;

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example/dash", active: false }],
    cdp: async (tabId, method, params) => {
      if (method === "Network.getResponseBody") {
        inFlightBodies += 1;
        maxConcurrentBodies = Math.max(maxConcurrentBodies, inFlightBodies);
        await sleep(20);
        inFlightBodies -= 1;
        return { body: JSON.stringify({ req: params.requestId }) };
      }
      if (method === "Runtime.evaluate" && (
        String(params?.expression || "").includes("root.innerText") ||
        String(params?.expression || "").includes("queryAllDeep(scope, 'table')")
      )) {
        inFlightFrameEvals += 1;
        maxConcurrentFrameEvals = Math.max(maxConcurrentFrameEvals, inFlightFrameEvals);
        await sleep(25);
        inFlightFrameEvals -= 1;
        if (String(params.expression).includes("queryAllDeep(scope, 'table')")) {
          return {
            result: {
              value: {
                tables: [{
                  kind: "table",
                  rows: [
                    { rowKey: "r:0", cells: [{ colKey: "h:0", text: "Key" }, { colKey: "h:1", text: "Val" }] },
                    { rowKey: "r:1", cells: [{ colKey: "h:0", text: "A" }, { colKey: "h:1", text: "1" }] }
                  ]
                }]
              }
            }
          };
        }
        return { result: { value: `Text from ctx ${params.contextId ?? "top"}` } };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  await sb.call("ensureAttached", TAB);
  // Seed 10 uncached JSON network responses
  for (let i = 1; i <= 10; i++) {
    const requestId = `net-${i}`;
    sb.debuggerEvent(TAB, "Network.requestWillBeSent", { requestId, type: "Fetch", request: { url: `https://api.example/item/${i}`, method: "GET" } });
    sb.debuggerEvent(TAB, "Network.responseReceived", {
      requestId, type: "Fetch", response: { url: `https://api.example/item/${i}`, status: 200, mimeType: "application/json" }
    });
    sb.debuggerEvent(TAB, "Network.loadingFinished", { requestId });
  }

  const netRes = (await sb.request({ type: "request", id: nextId(), command: "extract", tabId: TAB, mode: "network" })).response;
  assert.equal(netRes.ok, true);
  const parsed = JSON.parse(netRes.extractResult.jsonResult);
  assert.equal(parsed.length, 10);
  assert.equal(parsed[0].body.req, "net-10", "newest first ordering preserved");
  assert.equal(maxConcurrentBodies, 8, `expected concurrency cap of 8, got ${maxConcurrentBodies}`);

  // Parallel multi-frame auto extract (tables + text across top frame + 2 child frames)
  sb.eval(`
    const s = getOrCreateTabSession(${TAB});
    const fakeFrames = [
      { sessionId: null, contextId: 101, frameId: "f1", title: "Frame 1", url: "https://app.example/f1", offsetX: 0, offsetY: 0, width: 400, height: 400, hops: [] },
      { sessionId: null, contextId: 102, frameId: "f2", title: "Frame 2", url: "https://app.example/f2", offsetX: 0, offsetY: 0, width: 400, height: 400, hops: [] }
    ];
    discoverChildFrames = async () => fakeFrames;
  `);
  const autoRes = (await sb.request({ type: "request", id: nextId(), command: "extract", tabId: TAB, mode: "auto" })).response;
  assert.equal(autoRes.ok, true);
  assert.match(autoRes.extractResult.tablesMarkdown, /\| Key \| Val \|/);
  assert.match(autoRes.extractResult.text, /Text from ctx top/);
  assert.match(autoRes.extractResult.text, /\[iframe: Frame 1\]/);
  assert.match(autoRes.extractResult.text, /\[iframe: Frame 2\]/);
  assert.ok(maxConcurrentFrameEvals >= 4, `expected tables + text across 3 frames to run in parallel (peak=${maxConcurrentFrameEvals})`);
});
