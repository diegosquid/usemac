import test from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import vm from "node:vm";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox } = require("./support/background-sandbox.cjs");
const { createFakePages } = require("./support/fake-page.cjs");

const TAB = 101;
const HIDDEN = 102;
const JPEG = "/9j/4AAQSkZJRgABAQ==";
let counter = 0;
const nextId = () => `perf-${++counter}`;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function waitFor(predicate, message, timeoutMs = 2000) {
  const startedAt = Date.now();
  while (!predicate()) {
    if (Date.now() - startedAt > timeoutMs) throw new Error(`Timed out waiting for: ${message}`);
    await sleep(5);
  }
  return Date.now() - startedAt;
}

// --- 1. CDP Event-Driven waitForTabLoad + Lightweight Layout-Free Settle ---

test("ensureAttached enables Page.setLifecycleEventsEnabled + focus emulation, skips DOM.enable and sleep(25), and filters Target.setAutoAttach with fallback", async (t) => {
  // Part A: filter accepted, childFrames reported -> still zero 25ms sleep.
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://example.com/app", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: (_tabId, method) => {
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "top-1", loaderId: "L1" }, childFrames: [{ frame: { id: "child-1" } }] } };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  const t0 = performance.now();
  await sb.call("ensureAttached", TAB);
  const attachMs = performance.now() - t0;
  assert.ok(attachMs < 24, `cold attach with childFrames should not sleep 25ms (took ${attachMs.toFixed(1)}ms)`);

  const topCalls = sb.callsTo("debugger.sendCommand").filter((c) => c.args[0] === TAB && !c.args[3]);
  const topMethods = topCalls.map((c) => c.args[1]);
  assert.ok(topMethods.includes("Page.setLifecycleEventsEnabled"), "lifecycle events enabled");
  assert.ok(topMethods.includes("Emulation.setFocusEmulationEnabled"), "focus emulation enabled");
  assert.ok(!topMethods.includes("DOM.enable"), "DOM.enable is lazy, not sent on cold attach");
  assert.ok(!topMethods.includes("Emulation.setDeviceMetricsOverride"), "never calls setDeviceMetricsOverride");
  const autoAttach = topCalls.find((c) => c.args[1] === "Target.setAutoAttach");
  assert.deepEqual(autoAttach.args[2].filter, [{ type: "iframe", exclude: false }]);

  // OOPIF child target omits Network.enable and DOM.enable, keeps Runtime/Log/Page + filtered Target.setAutoAttach.
  sb.debuggerEvent(TAB, "Target.attachedToTarget", {
    sessionId: "oop-1",
    targetInfo: { type: "iframe", targetId: "tgt-1", url: "https://embed.example/frame" }
  });
  await sb.eval(`state.tabSessions.get(${TAB}).childTargets.get("oop-1").initPromise`);
  const childCalls = sb.callsTo("debugger.sendCommand").filter((c) => c.args[0] === TAB && c.args[3] === "oop-1");
  const childMethods = childCalls.map((c) => c.args[1]);
  assert.ok(!childMethods.includes("Network.enable"), "OOPIF skips Network.enable");
  assert.ok(!childMethods.includes("DOM.enable"), "OOPIF skips DOM.enable");
  assert.ok(childMethods.includes("Runtime.enable"));
  assert.ok(childMethods.includes("Log.enable"));
  assert.ok(childMethods.includes("Page.enable"));
  assert.deepEqual(childCalls.find((c) => c.args[1] === "Target.setAutoAttach").args[2].filter, [{ type: "iframe", exclude: false }]);

  // Part B: fallback when Target.setAutoAttach rejects filter and Page.setLifecycleEventsEnabled fails.
  const sbFallback = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://example.com/old-chrome", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: (_tabId, method, params) => {
      if (method === "Page.setLifecycleEventsEnabled") throw new Error("not supported");
      if (method === "Emulation.setFocusEmulationEnabled") throw new Error("not supported");
      if (method === "Target.setAutoAttach" && params?.filter) throw new Error("filter unsupported");
      return undefined;
    }
  });
  t.after(() => sbFallback.dispose());

  await sbFallback.call("ensureAttached", TAB);
  const attachCalls = sbFallback.callsTo("debugger.sendCommand").filter((c) => c.args[1] === "Target.setAutoAttach");
  assert.equal(attachCalls.length, 2, "retried Target.setAutoAttach without filter");
  assert.ok(Array.isArray(attachCalls[0].args[2].filter));
  assert.equal("filter" in attachCalls[1].args[2], false);
});

test("waitForTabLoad resolves immediately on CDP lifecycle events instead of waiting for slow tabs.onUpdated complete", async (t) => {
  for (const [label, emitEvent, checkField] of [
    ["domContentEventFired", (sb) => sb.debuggerEvent(TAB, "Page.domContentEventFired", {}), "domContentLoadedAt"],
    ["loadEventFired", (sb) => sb.debuggerEvent(TAB, "Page.loadEventFired", {}), "loadEventAt"],
    ["navigatedWithinDocument", (sb) => sb.debuggerEvent(TAB, "Page.navigatedWithinDocument", { frameId: "top-1", url: "https://example.com/spa#v2" }), "navigatedWithinDocumentAt"],
    ["firstContentfulPaint", (sb) => sb.debuggerEvent(TAB, "Page.lifecycleEvent", { frameId: "top-1", name: "firstContentfulPaint" }), "firstContentfulPaintAt"]
  ]) {
    await t.test(`resolves on ${label}`, async (t) => {
      const sb = createBackgroundSandbox({
        tabs: [{ id: TAB, windowId: 1, url: "https://example.com/slow-ads", status: "loading", active: false }],
        windows: [{ id: 1, focused: true }],
        cdp: (_tabId, method) => {
          if (method === "Page.getFrameTree") return { frameTree: { frame: { id: "top-1", loaderId: "L1" } } };
          return undefined;
        }
      });
      t.after(() => sb.dispose());
      await sb.call("ensureAttached", TAB);
      sb.debuggerEvent(TAB, "Page.frameStartedNavigating", {});

      const startedAt = performance.now();
      const pending = sb.call("waitForTabLoad", TAB, 3000);
      setTimeout(() => emitEvent(sb), 25);
      await pending;
      const elapsed = performance.now() - startedAt;

      assert.ok(elapsed < 400, `resolved via ${label} in ${elapsed.toFixed(1)}ms instead of 3000ms`);
      assert.ok(sb.eval(`state.tabSessions.get(${TAB}).lifecycle.${checkField} > 0`), `${checkField} timestamp tracked`);
    });
  }

  // Also track firstMeaningfulPaint and networkIdle timestamps, and keep tabs.onUpdated fallback when detached.
  const sbDetached = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://example.com/detached", status: "loading", active: false }],
    windows: [{ id: 1, focused: true }]
  });
  t.after(() => sbDetached.dispose());

  const startDetached = performance.now();
  const waitDetached = sbDetached.call("waitForTabLoad", TAB, 3000);
  setTimeout(() => {
    sbDetached.tabs.get(TAB).status = "complete";
    sbDetached.events.tabsUpdated.emit(TAB, { status: "complete" }, sbDetached.tabs.get(TAB));
  }, 30);
  await waitDetached;
  assert.ok(performance.now() - startDetached < 400, "detached fallback resolves on tabs.onUpdated complete");
});

test("waitForTabLoad lightweight settle avoids innerText layout thrash, resolves fast on sparse interactive pages, and caps <= 180ms/250ms", async (t) => {
  // Helper running LIGHTWEIGHT_LOAD_SETTLE_EXPR in a fake page context.
  async function runSettleInPage({ textContent = "", hasInteractive = false, busy = false, readyState = "complete", mutateAfterMs = null, mutateInteractive = false, mutateText = "" }) {
    let innerTextAccessed = false;
    const observers = new Set();
    const timers = new Set();
    const stateObj = { textContent, hasInteractive, busy, readyState };
    const body = {
      get textContent() { return stateObj.textContent; },
      get innerText() {
        innerTextAccessed = true;
        throw new Error("innerText must not be read when textContent is available");
      },
      querySelector: () => (stateObj.hasInteractive ? { tagName: "BUTTON" } : null)
    };
    const doc = {
      body,
      documentElement: {},
      get readyState() { return stateObj.readyState; },
      querySelector: (sel) => (sel.includes("aria-busy") && stateObj.busy ? { busy: true } : null),
      addEventListener() {},
      removeEventListener() {}
    };
    const ctx = vm.createContext({
      document: doc,
      Date,
      setTimeout(fn, ms) {
        const id = setTimeout(() => { timers.delete(id); fn(); }, ms);
        timers.add(id);
        return id;
      },
      clearTimeout(id) { timers.delete(id); clearTimeout(id); },
      MutationObserver: class {
        constructor(cb) { this.cb = cb; }
        observe() { observers.add(this); }
        disconnect() { observers.delete(this); }
      }
    });
    const sb = createBackgroundSandbox({
      tabs: [{ id: TAB, windowId: 1, url: "https://example.com/spa", status: "complete", active: false }],
      windows: [{ id: 1, focused: true }],
      cdp: (_tabId, method, params) => {
        if (method === "Runtime.evaluate" && params?.expression?.includes("INTERACTIVE_SEL")) {
          return Promise.resolve(vm.runInContext(params.expression, ctx)).then((value) => ({ result: { value } }));
        }
        return undefined;
      }
    });
    t.after(() => {
      for (const id of timers) clearTimeout(id);
      sb.dispose();
    });
    await sb.call("ensureAttached", TAB);
    if (mutateAfterMs != null) {
      setTimeout(() => {
        if (mutateInteractive) stateObj.hasInteractive = true;
        if (mutateText) stateObj.textContent = mutateText;
        stateObj.busy = false;
        for (const o of observers) o.cb([]);
      }, mutateAfterMs);
    }
    const t0 = performance.now();
    await sb.call("waitForTabLoad", TAB, 2000);
    return { elapsedMs: performance.now() - t0, innerTextAccessed };
  }

  // Case 1: Sparse login page (< 60 chars, 1 button) resolves immediately with zero innerText reads!
  const sparse = await runSettleInPage({ textContent: "Go", hasInteractive: true });
  assert.equal(sparse.innerTextAccessed, false, "never forced layout via innerText");
  assert.ok(sparse.elapsedMs < 50, `sparse interactive page resolved immediately (${sparse.elapsedMs.toFixed(1)}ms)`);

  // Case 2: SPA shell mounts interactive content at 25ms -> settles after ~60ms quiet window (< 160ms total).
  const spa = await runSettleInPage({ textContent: "", hasInteractive: false, mutateAfterMs: 25, mutateInteractive: true, mutateText: "Sign in" });
  assert.equal(spa.innerTextAccessed, false);
  assert.ok(spa.elapsedMs >= 70 && spa.elapsedMs < 180, `SPA settled cleanly in ${spa.elapsedMs.toFixed(1)}ms`);

  // Case 3: Interactive page stuck aria-busy caps at <= 180ms (not 450ms!).
  const busyInteractive = await runSettleInPage({ textContent: "Loading", hasInteractive: true, busy: true });
  assert.equal(busyInteractive.innerTextAccessed, false);
  assert.ok(busyInteractive.elapsedMs < 240, `busy interactive page capped ~180ms (got ${busyInteractive.elapsedMs.toFixed(1)}ms)`);

  // Case 4: Completely empty page caps at <= 250ms (not 450ms!).
  const emptyPage = await runSettleInPage({ textContent: "", hasInteractive: false });
  assert.equal(emptyPage.innerTextAccessed, false);
  assert.ok(emptyPage.elapsedMs < 320, `empty page capped ~250ms (got ${emptyPage.elapsedMs.toFixed(1)}ms)`);
});

// --- 2. waitForAXQuiet ---

test("waitForAXQuiet returns 0ms when idle, waits 50ms postNav / 100ms steady on AX updates, and honors maxWaitMs", async (t) => {
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://example.com/ax", active: false }],
    windows: [{ id: 1, focused: true }]
  });
  t.after(() => sb.dispose());
  await sb.call("ensureAttached", TAB);

  // Idle / no recent AX updates and not loading -> 0ms fast-path.
  const idle = await sb.call("waitForAXQuiet", TAB);
  assert.equal(idle.quiet, true);
  assert.equal(idle.waitedMs, 0);

  // Post-nav quiet window (~50ms).
  sb.debuggerEvent(TAB, "Accessibility.loadComplete", {});
  assert.ok(sb.eval(`state.tabSessions.get(${TAB}).lastAXUpdateMs > 0`));
  const tPost = performance.now();
  const postNav = await sb.call("waitForAXQuiet", TAB, { postNav: true, maxWaitMs: 500 });
  const postMs = performance.now() - tPost;
  assert.equal(postNav.quiet, true);
  assert.ok(postMs >= 40 && postMs < 150, `postNav settled after ~50ms quiet (took ${postMs.toFixed(1)}ms)`);

  // Steady quiet window (~100ms), reset when another Accessibility.nodesUpdated arrives.
  sb.debuggerEvent(TAB, "Accessibility.nodesUpdated", {});
  setTimeout(() => sb.debuggerEvent(TAB, "Accessibility.nodesUpdated", {}), 40);
  const tSteady = performance.now();
  const steady = await sb.call("waitForAXQuiet", TAB, { postNav: false, maxWaitMs: 500 });
  const steadyMs = performance.now() - tSteady;
  assert.equal(steady.quiet, true);
  assert.ok(steadyMs >= 120 && steadyMs < 260, `steady waited 40ms + 100ms quiet (took ${steadyMs.toFixed(1)}ms)`);

  // Continuous AX flood hits maxWaitMs cap cleanly.
  const flood = setInterval(() => sb.debuggerEvent(TAB, "Accessibility.nodesUpdated", {}), 20);
  t.after(() => clearInterval(flood));
  sb.debuggerEvent(TAB, "Accessibility.nodesUpdated", {});
  const tCap = performance.now();
  const capped = await sb.call("waitForAXQuiet", TAB, { postNav: false, maxWaitMs: 120 });
  clearInterval(flood);
  assert.equal(capped.quiet, false);
  assert.ok(performance.now() - tCap >= 100 && performance.now() - tCap < 240);
});

// --- 3. ensureDomainEnabled, MAX_CONCURRENT_ATTACHED_TABS = 8, and Ref Clearing on Navigation ---

test("ensureDomainEnabled is lazy and idempotent, MAX_CONCURRENT_ATTACHED_TABS is 8, and Page.frameNavigated clears refs", async (t) => {
  const tabs = Array.from({ length: 9 }, (_, i) => ({
    id: 200 + i, windowId: 1, url: `https://example.com/t${i}`, active: i === 0
  }));
  const sb = createBackgroundSandbox({ tabs, windows: [{ id: 1, focused: true }] });
  t.after(() => sb.dispose());

  assert.equal(sb.eval("MAX_CONCURRENT_ATTACHED_TABS"), 8);

  // Attach 8 tabs concurrently without eviction.
  for (let i = 0; i < 8; i++) {
    await sb.call("ensureAttached", 200 + i);
  }
  assert.equal(sb.attached.size, 8, "all 8 tabs stay attached");

  // Lazy idempotent ensureDomainEnabled with concurrent deduplication.
  const [a1, a2, a3] = await Promise.all([
    sb.call("ensureDomainEnabled", 200, "Accessibility"),
    sb.call("ensureDomainEnabled", 200, "Accessibility"),
    sb.call("ensureDomainEnabled", 200, "DOM")
  ]);
  assert.deepEqual([a1, a2, a3], [true, true, true]);
  assert.equal(sb.eval("state.tabSessions.get(200).axEnabled"), true);
  await sb.call("ensureDomainEnabled", 200, "Accessibility");
  const axCalls = sb.callsTo("debugger.sendCommand").filter((c) => c.args[0] === 200 && c.args[1] === "Accessibility.enable");
  const domCalls = sb.callsTo("debugger.sendCommand").filter((c) => c.args[0] === 200 && c.args[1] === "DOM.enable");
  assert.equal(axCalls.length, 1, "Accessibility.enable sent exactly once");
  assert.equal(domCalls.length, 1, "DOM.enable sent lazily once");

  // 9th attach evicts the oldest (tab 200).
  await sb.call("ensureAttached", 208);
  assert.equal(sb.attached.size, 8);
  assert.equal(sb.attached.has(200), false, "oldest evicted on 9th tab");
  assert.equal(sb.attached.has(208), true);

  // Top-frame Page.frameNavigated clears elementFrameMap, frameSlots, elementBackendNodes, and backendToRef.
  sb.eval(`
    const s = state.tabSessions.get(201);
    s.elementFrameMap.set("@b1", { frameId: "top" });
    s.frameSlots.set("f1", 2);
    s.nextFrameSlot = 3;
    s.elementBackendNodes.set("@b1", { backendNodeId: 42 });
    s.backendToRef.set("top:42", "@b1");
  `);
  // Child-frame navigation must NOT wipe top-frame refs.
  sb.debuggerEvent(201, "Page.frameNavigated", { frame: { id: "child", parentId: "top", url: "https://example.com/sub" } });
  assert.equal(sb.eval("state.tabSessions.get(201).elementFrameMap.size"), 1);
  assert.equal(sb.eval("state.tabSessions.get(201).elementBackendNodes.size"), 1);

  // Top-frame navigation wipes all refs and frame slots.
  sb.debuggerEvent(201, "Page.frameNavigated", { frame: { id: "top", url: "https://example.com/next" } });
  assert.equal(sb.eval("state.tabSessions.get(201).elementFrameMap.size"), 0);
  assert.equal(sb.eval("state.tabSessions.get(201).frameSlots.size"), 0);
  assert.equal(sb.eval("state.tabSessions.get(201).nextFrameSlot"), 1);
  assert.equal(sb.eval("state.tabSessions.get(201).elementBackendNodes.size"), 0);
  assert.equal(sb.eval("state.tabSessions.get(201).backendToRef.size"), 0);
});

// --- 4. Eliminate Live Preview Contention During Hot Actions ---

test("capturePumpTimer pauses during active commands, screencast throttles with everyNthFrame=3, idle pump decays/stops, and syncTabVisibility does not block tabQueues", async (t) => {
  let screenshotDelayMs = 0;
  const sb = createBackgroundSandbox({
    tabs: [
      { id: TAB, windowId: 1, url: "https://example.com/visible", active: true },
      { id: HIDDEN, windowId: 1, url: "https://example.com/hidden", active: false }
    ],
    windows: [{ id: 1, focused: true }],
    cdp: async (_tabId, method) => {
      if (method === "Page.captureScreenshot") {
        if (screenshotDelayMs > 0) await sleep(screenshotDelayMs);
        return { data: JPEG };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  // Shorten pump tick & idle decay for deterministic fast test.
  sb.eval(`
    PREVIEW_TIMING.captureIntervalMs = 40;
    PREVIEW_TIMING.captureStaleMs = 35;
    PREVIEW_TIMING.idleSlowAfterMs = 180;
    PREVIEW_TIMING.idleSlowIntervalMs = 120;
    PREVIEW_TIMING.idleStopAfterMs = 360;
    PREVIEW_TIMING.minPreviewIntervalMs = 400;
    PREVIEW_TIMING.screencastMinIntervalMs = 120;
  `);

  const shotsFor = (tabId) => sb.callsTo("debugger.sendCommand").filter((c) => c.args[0] === tabId && c.args[1] === "Page.captureScreenshot").length;

  // Observe hidden tab: starts streaming with everyNthFrame: 3, emits 1 frame on endTabActivity.
  const obs = (await sb.request({ type: "request", id: nextId(), command: "observe", tabId: HIDDEN })).response;
  assert.equal(obs.ok, true);
  const startCast = sb.callsTo("debugger.sendCommand").find((c) => c.args[0] === HIDDEN && c.args[1] === "Page.startScreencast");
  assert.equal(startCast.args[2].everyNthFrame, 3, "Page.startScreencast uses everyNthFrame: 3");
  assert.equal(shotsFor(HIDDEN), 1, "only 1 preview frame emitted at endTabActivity (none in ensureStreaming/startTabActivity)");

  // While activity is active on HIDDEN, capturePumpTimer MUST pause (0 screenshots over 180ms!).
  const reqId = nextId();
  const session = sb.call("startTabActivity", HIDDEN, reqId);
  const shotsBeforeActivity = shotsFor(HIDDEN);
  await sleep(180);
  assert.equal(shotsFor(HIDDEN), shotsBeforeActivity, "zero pump or startTabActivity screenshots during active command");

  // Screencast burst: all frames acked promptly, SW throttles forwarding to >= screencastMinIntervalMs.
  const framesBeforeCast = sb.sent.filter((f) => f.type === "frame" && f.tabId === HIDDEN).length;
  for (let i = 1; i <= 5; i++) {
    sb.debuggerEvent(HIDDEN, "Page.screencastFrame", { data: `sc-${i}`, sessionId: 50 + i });
  }
  const acks = sb.callsTo("debugger.sendCommand").filter((c) => c.args[0] === HIDDEN && c.args[1] === "Page.screencastFrameAck");
  assert.equal(acks.length, 5, "all 5 burst screencast frames acked promptly");
  assert.equal(sb.sent.filter((f) => f.type === "frame" && f.tabId === HIDDEN).length, framesBeforeCast + 1, "burst throttled to 1 forwarded WS frame");
  sb.call("endTabActivity", session, reqId);

  // Idle decay stops the background capturePumpTimer cleanly after idleStopAfterMs while keeping debugger attached.
  await waitFor(() => sb.eval(`state.tabSessions.get(${HIDDEN}).capturePumpTimer === null`), "idle pump to stop", 1200);
  assert.equal(sb.attached.has(HIDDEN), true, "debugger stays attached after idle pump stops");

  // syncTabVisibility must NOT block state.tabQueues behind a slow Page.captureScreenshot!
  screenshotDelayMs = 220;
  sb.activateTab(HIDDEN);
  const tSync = performance.now();
  await waitFor(() => sb.eval("state.tabQueues.size === 0"), "visibility sync queue drain", 1000);
  const syncQueueMs = performance.now() - tSync;
  assert.ok(syncQueueMs < 100, `syncTabVisibility released state.tabQueues in ${syncQueueMs.toFixed(1)}ms without waiting 220ms for screenshot`);
});

// --- 5. Fast focus-guard.js Event-Driven Cache ---

test("focus-guard caches focus & active tabs via events and eliminates redundant windows.getLastFocused + tabs.query IPCs", async (t) => {
  const sb = createBackgroundSandbox({
    tabs: [
      { id: 11, windowId: 1, url: "https://mail.example.com/", active: true },
      { id: 12, windowId: 1, url: "https://docs.example.com/", active: false }
    ],
    windows: [{ id: 1, focused: false }]
  });
  t.after(() => sb.dispose());

  let getLastFocusedCalls = 0;
  let tabsQueryCalls = 0;
  const origGetLastFocused = sb.chrome.windows.getLastFocused;
  const origTabsQuery = sb.chrome.tabs.query;
  sb.chrome.windows.getLastFocused = async (...args) => { getLastFocusedCalls++; return origGetLastFocused(...args); };
  sb.chrome.tabs.query = async (...args) => { tabsQueryCalls++; return origTabsQuery(...args); };

  // Cold arm: 1 getLastFocused + 1 tabs.query to seed cache.
  assert.equal(await sb.call("armFocusGuard", "req-1"), true);
  assert.equal(getLastFocusedCalls, 1);
  assert.equal(tabsQueryCalls, 1);

  // Warm subsequent arms (both while armed and after grace expires within cache TTL): ZERO extra IPCs!
  assert.equal(await sb.call("armFocusGuard", "req-2"), true);
  sb.call("disarmFocusGuard", "req-1");
  sb.call("disarmFocusGuard", "req-2");
  sb.eval("focusGuard.graceUntil = 0");
  assert.equal(await sb.call("armFocusGuard", "req-3"), true);
  assert.equal(getLastFocusedCalls, 1, "zero extra windows.getLastFocused IPCs");
  assert.equal(tabsQueryCalls, 1, "zero extra tabs.query IPCs");

  // tabs.onActivated updates the cached baseline for future fresh arms without calling tabs.query.
  sb.call("disarmFocusGuard", "req-3");
  sb.eval("focusGuard.graceUntil = 0");
  sb.activateTab(12);
  assert.equal(await sb.call("armFocusGuard", "req-4"), true);
  assert.equal(sb.eval("focusGuard.baseline.get(1)"), 12, "baseline picked up tab 12 from event cache");
  assert.equal(tabsQueryCalls, 1, "still zero extra tabs.query IPCs");

  // windows.onFocusChanged to focused skips arming with zero IPCs; switching back to -1 re-arms with zero IPCs.
  sb.call("disarmFocusGuard", "req-4");
  sb.events.windowsFocusChanged.emit(1);
  assert.equal(await sb.call("armFocusGuard", "req-5"), false);
  sb.events.windowsFocusChanged.emit(-1);
  assert.equal(await sb.call("armFocusGuard", "req-6"), true);
  assert.equal(getLastFocusedCalls, 1, "onFocusChanged kept focus cache warm with 0 IPCs");
  assert.equal(tabsQueryCalls, 1);
});

// --- 6. Fast tab-indicator.js Hidden-Tab Fast-Path & Single-rAF Visible Hide ---

test("withTabIndicatorHidden fast-paths hidden tabs without waiting on queued renderChain and hides visible pills with <= 35ms single-rAF cap", async (t) => {
  const shownAtCapture = [];
  const pages = createFakePages((tabId, method) => {
    if (method === "Page.captureScreenshot") {
      shownAtCapture.push(pages.page(tabId).shown);
      return { data: JPEG };
    }
    return undefined;
  });
  const sb = createBackgroundSandbox({
    tabs: [
      { id: TAB, windowId: 1, url: "https://example.com/visible", active: true },
      { id: HIDDEN, windowId: 1, url: "https://example.com/hidden", active: false }
    ],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => pages.cdp(tabId, method, params)
  });
  pages.attach(sb);
  t.after(() => { pages.dispose(); sb.dispose(); });

  // Part A: Hidden tab with a slow 200ms renderChain queued 1ms earlier by startTabActivity.
  await sb.call("ensureAttached", HIDDEN);
  sb.eval(`
    const __origVisible = isTabVisibleToUser;
    isTabVisibleToUser = async (id, known) => {
      if (id === ${HIDDEN}) await new Promise((r) => setTimeout(r, 200));
      return __origVisible(id, known);
    };
  `);
  sb.call("startTabActivity", HIDDEN, "hidden-act");
  assert.equal(sb.eval(`state.tabSessions.get(${HIDDEN}).tabIndicator.renderQueued || state.tabSessions.get(${HIDDEN}).tabIndicator.renderInFlight`), true);

  const tHidden = performance.now();
  const hiddenRes = await sb.call("withTabIndicatorHidden", HIDDEN, async () => "fast-capture");
  const hiddenMs = performance.now() - tHidden;
  assert.equal(hiddenRes, "fast-capture");
  assert.ok(hiddenMs < 50, `hidden tab withTabIndicatorHidden did not block on 200ms renderChain (took ${hiddenMs.toFixed(1)}ms)`);

  // Part B: Visible tab where pill IS shown -> hides before capture, and even if rAF stalls, caps at ~35ms (not 120ms!).
  const obs = (await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB })).response;
  assert.equal(obs.ok, true);
  const page = pages.page(TAB);
  await waitFor(() => page.shown, "visible pill to show");

  // Stall requestAnimationFrame in the page world to verify the 35ms cap (old code took 120ms).
  page.world.context.requestAnimationFrame = () => 0;
  shownAtCapture.length = 0;
  const tVis = performance.now();
  await sb.call("withTabIndicatorHidden", TAB, () => sb.call("sendCDP", TAB, "Page.captureScreenshot", { format: "jpeg" }));
  const visMs = performance.now() - tVis;
  assert.deepEqual(shownAtCapture, [false], "pill was hidden before Page.captureScreenshot ran");
  assert.ok(visMs < 85, `visible hide capped at 35ms instead of 120ms (took ${visMs.toFixed(1)}ms)`);
  assert.equal(page.shown, true, "pill restored after capture");
});

// --- 7. Regression: tab_url loading preservation + concurrent eviction safety ---

test("onCreated and onUpdated tab_url emitters always send boolean loading (preserving loading: true mid-navigation)", async (t) => {
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://old.example/", status: "complete", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  t.after(() => sb.dispose());
  sb.markReady();

  // 1) onCreated with status: "loading" or pendingUrl emits loading: true; settled blank emits loading: false
  sb.call("emitTabCreatedUrl", {
    id: 501,
    windowId: 1,
    url: "about:blank",
    pendingUrl: "https://dest.example/",
    title: "",
    status: "loading",
    active: false
  });
  sb.call("emitTabCreatedUrl", {
    id: 502,
    windowId: 1,
    url: "https://ready.example/",
    title: "Ready",
    status: "complete",
    active: false
  });

  // 2) onUpdated with URL/title change while tab.status === "loading" MUST emit loading: true (never undefined)
  sb.events.tabsUpdated.emit(
    TAB,
    { url: "https://mid.example/step1" },
    { id: TAB, windowId: 1, url: "https://mid.example/step1", title: "Loading...", status: "loading", active: true }
  );
  sb.events.tabsUpdated.emit(
    TAB,
    { title: "Almost there" },
    { id: TAB, windowId: 1, url: "https://mid.example/step1", pendingUrl: "https://final.example/dest", title: "Almost there", status: "complete", active: true }
  );
  // 3) onUpdated with SPA URL change when status === "complete" and no pendingUrl emits loading: false
  sb.events.tabsUpdated.emit(
    TAB,
    { url: "https://final.example/dest#v2" },
    { id: TAB, windowId: 1, url: "https://final.example/dest#v2", title: "Done", status: "complete", active: true }
  );

  const tabUrlMsgs = sb.sent.filter((f) => f.type === "tab_url");
  assert.equal(tabUrlMsgs.length, 5);
  assert.equal(tabUrlMsgs[0].tabId, 501);
  assert.equal(tabUrlMsgs[0].loading, true);
  assert.equal(tabUrlMsgs[1].tabId, 502);
  assert.equal(tabUrlMsgs[1].loading, false);
  assert.equal(tabUrlMsgs[2].url, "https://mid.example/step1");
  assert.equal(tabUrlMsgs[2].loading, true, "URL change while tab.status === 'loading' keeps loading: true");
  assert.equal(tabUrlMsgs[3].pendingUrl, "https://final.example/dest");
  assert.equal(tabUrlMsgs[3].loading, true, "title change with pendingUrl keeps loading: true");
  assert.equal(tabUrlMsgs[4].url, "https://final.example/dest#v2");
  assert.equal(tabUrlMsgs[4].loading, false, "settled SPA URL change sends loading: false");
});

test("evictOldestSessionIfNeeded marks evicting synchronously so >8 concurrent attaches never evict the same tab twice", async (t) => {
  const tabs = Array.from({ length: 11 }, (_, i) => ({
    id: 300 + i,
    windowId: 1,
    url: `https://example.com/p${i}`,
    active: i === 0
  }));
  const sb = createBackgroundSandbox({ tabs, windows: [{ id: 1, focused: true }] });
  t.after(() => sb.dispose());
  sb.markReady();

  // Fill all 8 concurrent attached slots with deterministic ascending timestamps.
  for (let i = 0; i < 8; i++) {
    await sb.call("ensureAttached", 300 + i);
    sb.eval(`state.tabSessions.get(${300 + i}).lastActiveAt = ${1000 + i * 10};`);
  }
  assert.equal(sb.attached.size, 8);

  // Add async delay to detach so concurrent evictOldestSessionIfNeeded calls overlap mid-eviction.
  const origDetach = sb.chrome.debugger.detach;
  sb.chrome.debugger.detach = async (target) => {
    await sleep(25);
    return origDetach(target);
  };

  // Fire 3 concurrent attaches beyond the 8-tab cap.
  await Promise.all([
    sb.call("ensureAttached", 308),
    sb.call("ensureAttached", 309),
    sb.call("ensureAttached", 310)
  ]);

  const evictedEvents = sb.sent.filter((f) => f.type === "stream_stopped" && f.reason === "evicted");
  const evictedIds = evictedEvents.map((f) => f.tabId).sort((a, b) => a - b);
  assert.deepEqual(evictedIds, [300, 301, 302], "each concurrent attach evicted a distinct oldest tab");
  assert.equal(sb.attached.size, 8, "attached tab count never exceeds MAX_CONCURRENT_ATTACHED_TABS (8)");
  assert.equal(sb.attached.has(308), true);
  assert.equal(sb.attached.has(309), true);
  assert.equal(sb.attached.has(310), true);
});
