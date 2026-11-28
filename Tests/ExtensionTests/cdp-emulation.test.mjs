import assert from "node:assert/strict";
import test from "node:test";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox } = require("./support/background-sandbox.cjs");
const { fakeImageApis } = require("./support/fake-jpeg.cjs");
const { createScrollPage } = require("./support/fake-scroll-page.cjs");
const KEY = "usemacTabEmulation";
const OWNED = 51;
const USER = 52;
const METRICS = "Emulation.setDeviceMetricsOverride";
const CLEAR_METRICS = "Emulation.clearDeviceMetricsOverride";
const MEDIA = "Emulation.setEmulatedMedia";
const TOUCH = "Emulation.setTouchEmulationEnabled";
const MOUSE_TOUCH = "Emulation.setEmitTouchEventsForMouse";
let reqId = 0;

function make(t, options = {}) {
  const sb = createBackgroundSandbox({
    tabs: [
      { id: OWNED, url: "https://example.com/owned", width: 1500, height: 950 },
      { id: USER, url: "https://example.com/user", active: true, groupId: 70 }
    ],
    groups: [{ id: 70, windowId: 1, title: "UseMac" }],
    session: { usemacOwnedTabIds: [OWNED] },
    ...options
  });
  t.after(() => {
    // UseMac never resizes a tab: no emulation path may touch its viewport metrics.
    assert.deepEqual([...cdp(sb, METRICS), ...cdp(sb, CLEAR_METRICS)], []);
    sb.dispose();
  });
  return sb;
}

async function request(sb, req) {
  return (await sb.request({ id: ++reqId, tabId: OWNED, ...req })).response;
}

const act = (sb, emulation, tabId = OWNED) => request(sb, { command: "act", tabId, emulation, returnObservation: false });
const cdp = (sb, method) => sb.callsTo("debugger.sendCommand").filter(({ args }) => args[1] === method);
const storeIdle = async (sb) => {
  await sb.eval("emulationStoreQueue");
  await Promise.all([...sb.eval("state.tabQueues.values()")]);
  await sb.eval("emulationStoreQueue");
};

test("open and act reject emulation on a user tab before any activation, grouping, attach or navigation", async (t) => {
  const sb = make(t);
  const emulation = { colorScheme: "dark", touch: true };
  const responses = [
    await act(sb, emulation, USER),
    await request(sb, { command: "open", tabId: USER, url: "https://example.com/other", activate: true, emulation }),
    await request(sb, { command: "open", tabId: USER, url: "", activate: true, emulation })
  ];
  for (const { ok, error } of responses) {
    assert.equal(ok, false);
    assert.equal(error.code, "INVALID_ARGUMENT");
    assert.match(error.message, /UseMac-owned background tabs/);
  }
  assert.deepEqual(sb.callsTo("tabs.update"), []);
  assert.deepEqual(sb.callsTo("tabs.group"), []);
  assert.deepEqual(sb.callsTo("debugger.attach"), []);
  assert.deepEqual(sb.callsTo("debugger.sendCommand"), []);
});

test("new UseMac tabs and windows apply their emulation before the first navigation out of about:blank", async (t) => {
  const sb = make(t);
  for (const newWindow of [false, true]) {
    const response = await request(sb, {
      command: "open", tabId: null, newWindow, url: "https://example.com/new", emulation: { colorScheme: "dark", touch: true }
    });
    assert.equal(response.ok, true, JSON.stringify(response.error));
    const calls = sb.callsTo("debugger.sendCommand").filter(({ args }) => args[0] === response.tabId);
    const navigation = calls.findIndex(({ args }) => args[1] === "Runtime.evaluate" && /^location\.replace/.test(args[2].expression));
    assert.ok(navigation > 0);
    for (const method of [MEDIA, TOUCH, MOUSE_TOUCH]) {
      const index = calls.findIndex(({ args }) => args[1] === method);
      assert.ok(index >= 0 && index < navigation, method);
    }
    assert.equal(sb.session[KEY][response.tabId].spec.colorScheme, "dark");
  }
});

test("emulation refuses every viewport field and device preset, and validates color scheme and touch", async (t) => {
  const sb = make(t);
  for (const bad of [
    { preset: "mobile" }, { preset: "tablet" }, { preset: "desktop" }, { width: 390, height: 844 }, { width: 900 },
    { scale: 2 }, { deviceScaleFactor: 2 }, { mobile: true }, { colorScheme: "dark", width: 400, height: 400 }
  ]) {
    const response = await act(sb, bad);
    assert.equal(response.error?.code, "INVALID_ARGUMENT", JSON.stringify(bad));
    assert.match(response.error.message, /never changes a tab's viewport/, JSON.stringify(bad));
  }
  for (const bad of [{ preset: "phone" }, { colorScheme: "ultraviolet" }, { touch: "yes" }, {}, { preset: "reset", touch: true }]) {
    assert.equal((await act(sb, bad)).error?.code, "INVALID_ARGUMENT", JSON.stringify(bad));
  }
  assert.deepEqual(sb.callsTo("debugger.attach"), []);
  assert.equal((await act(sb, { colorScheme: "light" })).ok, true);
  assert.equal((await act(sb, { touch: true })).ok, true);
  assert.deepEqual(cdp(sb, TOUCH).map(({ args }) => args[2].enabled), [false, true]);
  assert.equal(cdp(sb, "Emulation.setUserAgentOverride").length, 0);
});

test("partial CDP failure rolls back media and touch without committing failed storage", async (t) => {
  let failOnce = false;
  const sb = make(t, { cdp(_, method) {
    if (method === TOUCH && failOnce) {
      failOnce = false;
      throw new Error("touch failed mid-update");
    }
  } });
  assert.equal((await act(sb, { colorScheme: "light", touch: true })).ok, true);
  const previous = structuredClone(sb.session[KEY]);
  failOnce = true;
  const failed = await act(sb, { colorScheme: "dark", touch: false });
  assert.equal(failed.ok, false);
  assert.match(failed.error.message, /touch failed mid-update/);
  assert.deepEqual(sb.session[KEY], previous);
  assert.deepEqual(cdp(sb, MEDIA).map(({ args }) => args[2].features[0].value), ["light", "dark", "light"]);
  assert.equal(cdp(sb, TOUCH).at(-1).args[2].enabled, true);
});

test("a private handoff arriving during persistence rolls emulation back in CDP and storage", async (t) => {
  const sb = make(t);
  assert.equal((await act(sb, { colorScheme: "light" })).ok, true);
  const previous = structuredClone(sb.session[KEY]);
  const set = sb.chrome.storage.session.set;
  let markWriteStarted;
  let releaseWrite;
  const writeStarted = new Promise((resolve) => { markWriteStarted = resolve; });
  const finishWrite = new Promise((resolve) => { releaseWrite = resolve; });
  sb.chrome.storage.session.set = async (items) => {
    if (items[KEY]?.[OWNED]?.spec.colorScheme === "dark") {
      markWriteStarted();
      await finishWrite;
    }
    return set(items);
  };
  const pending = act(sb, { colorScheme: "dark" });
  await writeStarted;
  await sb.deliver({ type: "tab_control", state: "human_handoff", tabId: OWNED });
  releaseWrite();
  assert.equal((await pending).error.code, "CANCELLED");
  assert.deepEqual(sb.session[KEY], previous);
  assert.deepEqual(cdp(sb, MEDIA).map(({ args }) => args[2].features[0]?.value), ["light", "dark", "light"]);
});

test("OOPIF initialization applies child media and touch but keeps Chromium mouse-to-touch on the top target", async (t) => {
  const sb = make(t);
  assert.equal((await act(sb, { colorScheme: "dark", touch: true })).ok, true);
  sb.debuggerEvent(OWNED, "Target.attachedToTarget", { sessionId: "oop", targetInfo: { type: "iframe" } });
  await sb.eval('state.tabSessions.get(51).childTargets.get("oop").initPromise');
  assert.equal(cdp(sb, MEDIA).at(-1).args[3], "oop");
  assert.equal(cdp(sb, MEDIA).at(-1).args[2].features[0].value, "dark");
  assert.equal(cdp(sb, TOUCH).at(-1).args[3], "oop");
  assert.equal(cdp(sb, TOUCH).at(-1).args[2].enabled, true);
  assert.equal(cdp(sb, MOUSE_TOUCH).length, 1);
});

test("emulation never sets the measured viewport: an unmeasurable page still reports the tab's own size", async (t) => {
  const sb = make(t, { zoom: () => 0.8 });
  assert.equal((await act(sb, { colorScheme: "dark", touch: true })).ok, true);
  const viewport = JSON.parse(sb.eval("JSON.stringify(state.tabSessions.get(51).liveViewport)"));
  assert.notEqual(viewport.width, 390);
  assert.notEqual(viewport.height, 844);
});

test("a spec stored by an older build with viewport fields restores only color scheme and touch", async (t) => {
  const stored = { [OWNED]: { spec: { width: 390, height: 844, scale: 3, mobile: true, touch: true, colorScheme: "dark" }, generation: 1 } };
  const sb = make(t, { session: { usemacOwnedTabIds: [OWNED], [KEY]: stored } });
  assert.equal((await request(sb, { command: "observe" })).ok, true);
  assert.equal(cdp(sb, MEDIA).at(-1).args[2].features[0].value, "dark");
  assert.equal(cdp(sb, TOUCH).at(-1).args[2].enabled, true);
});

test("fullPage stitch fills scroll-snap gaps with effective page background or the dark emulation default", async (t) => {
  for (const [computed, expected] of [[null, "#121212"], ["rgb(32, 40, 48)", "rgb(32, 40, 48)"]]) {
    const { OffscreenCanvas } = fakeImageApis();
    const fills = [];
    class TracedCanvas extends OffscreenCanvas {
      getContext(...args) {
        const ctx = super.getContext(...args);
        ctx.fillRect = () => fills.push(ctx.fillStyle);
        return ctx;
      }
    }
    const page = createScrollPage({
      viewport: { width: 390, height: 400 }, content: { width: 390, height: 1100 }, dpr: 1
    });
    const sb = make(t, {
      imageApis: { OffscreenCanvas: TracedCanvas },
      cdp(tabId, method, params) {
        if (method === "Runtime.evaluate" && params.expression?.includes(".backgroundColor")) return { result: { value: computed } };
        if (method === "Runtime.evaluate" && params.expression?.includes("top: 400,")) {
          // Chrome can land beyond our requested next row when a CSS scroll-snap point wins.
          return page.cdp(tabId, method, { expression: params.expression.replace("top: 400,", "top: 500,") });
        }
        return page.cdp(tabId, method, params);
      }
    });
    sb.eval("FULL_PAGE_LIMITS.settleMs = 0");
    assert.equal((await act(sb, { colorScheme: "dark" })).ok, true);
    const screenshot = await request(sb, { command: "screenshot", fullPage: true });
    assert.equal(screenshot.ok, true, JSON.stringify(screenshot.error));
    assert.deepEqual(fills, [expected]);
    assert.equal(page.shots[1].scroll.y, 500, "the second tile leaves a 100px scroll-snap gap");
  }
});

test("emulation survives idle detach and MV3 restart, but stored overrides never restore on an unowned tab", async (t) => {
  const first = make(t);
  assert.equal((await act(first, { colorScheme: "light" })).ok, true);
  await first.call("stopStreamingAndDetach", OWNED, true, "idle");
  assert.equal(first.session[KEY][OWNED].generation, 1);
  const sb = make(t, { session: { ...first.session, [KEY]: { ...first.session[KEY], [USER]: first.session[KEY][OWNED] } } });
  assert.equal((await request(sb, { command: "observe" })).ok, true);
  assert.equal((await request(sb, { command: "observe", tabId: USER })).ok, true);
  assert.deepEqual(cdp(sb, MEDIA).filter(({ args }) => args[2].features.length).map(({ args }) => [args[0], args[2].features[0].value]), [[OWNED, "light"]]);
});

test("reset, ended, browser removal and user detach clear only the relevant persisted emulation", async (t) => {
  const sb = make(t);
  assert.equal((await act(sb, { colorScheme: "dark", touch: true })).ok, true);
  const before = structuredClone(sb.session[KEY]);
  for (const state of ["human_handoff", "handoff_ended"]) {
    await sb.deliver({ type: "tab_control", state, tabId: OWNED });
    assert.deepEqual(sb.session[KEY], before);
  }
  await sb.deliver({ type: "tab_control", state: "ended", keepTabIds: [OWNED] });
  await storeIdle(sb);
  assert.deepEqual(sb.session[KEY], before);
  await sb.deliver({ type: "tab_control", state: "ended", keepTabIds: [] });
  await storeIdle(sb);
  assert.deepEqual(sb.session[KEY], {});
  assert.deepEqual(cdp(sb, MEDIA).at(-1).args[2].features, []);
  assert.equal((await act(sb, { colorScheme: "light" })).ok, true);
  assert.equal((await act(sb, { preset: "reset" })).ok, true);
  assert.deepEqual(sb.session[KEY], {});
  assert.equal((await act(sb, { colorScheme: "light" })).ok, true);

  sb.attached.delete(OWNED);
  sb.chrome.debugger.onDetach.emit({ tabId: OWNED }, "canceled_by_user");
  await storeIdle(sb);
  assert.deepEqual(sb.session[KEY], {});
  assert.ok(sb.sent.some((frame) => frame.type === "stream_stopped" && frame.reason === "canceled_by_user"));
  const previousAttachCount = sb.callsTo("debugger.attach").length;
  await assert.rejects(sb.call("ensureAttached", OWNED), (error) => error.code === "CANCELLED");
  assert.equal(sb.callsTo("debugger.attach").length, previousAttachCount);
  assert.equal((await act(sb, { colorScheme: "dark", touch: true })).ok, true);
  await sb.chrome.tabs.remove(OWNED);
  await storeIdle(sb);
  assert.deepEqual(sb.session[KEY], {});
});

test("close_owned_tabs cleans emulation for tabs actually closed and retains the requested tabs", async (t) => {
  const sb = make(t);
  assert.equal((await act(sb, { colorScheme: "dark", touch: true })).ok, true);
  assert.equal((await request(sb, { command: "close_owned_tabs", keepTabIds: [OWNED] })).keptTabs[0].tabId, OWNED);
  assert.ok(sb.session[KEY][OWNED]);
  assert.equal((await request(sb, { command: "close_owned_tabs" })).closedTabs[0].tabId, OWNED);
  assert.deepEqual(sb.session[KEY], {});
});
