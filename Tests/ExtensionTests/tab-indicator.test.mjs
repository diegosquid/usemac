import test from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox } = require("./support/background-sandbox.cjs");
const { createFakePages, FakeDocument, PILL_RECT } = require("./support/fake-page.cjs");

// The pill on a tab UseMac controls (#27), drawn through the debugger into the "usemac" isolated world.
// The fake pages run the real page script (usemacTabIndicatorPage) against a small DOM.
const VISIBLE = 31;
const HIDDEN = 32;
const JPEG = "/9j/4AAQSkZJRgABAQ==";
const DEFAULT_AGENT_LABEL = "UseMac";

let counter = 0;
const nextId = () => `indicator-${++counter}`;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function waitFor(predicate, message, timeoutMs = 2000) {
  const startedAt = Date.now();
  while (!predicate()) {
    if (Date.now() - startedAt > timeoutMs) throw new Error(`Timed out waiting for: ${message}`);
    await sleep(5);
  }
  return Date.now() - startedAt;
}

/** `fallback` answers the CDP calls the fake page does not (screenshots, input). */
function withSandbox(t, { fallback = () => undefined, timing = {} } = {}) {
  const pages = createFakePages((tabId, method, params) => {
    const answer = fallback(tabId, method, params, pages);
    if (answer !== undefined) return answer;
    if (method === "Page.captureScreenshot") return { data: JPEG };
    return undefined;
  });
  const sb = createBackgroundSandbox({
    tabs: [
      { id: VISIBLE, windowId: 1, url: "https://example.com/visible", active: true },
      { id: HIDDEN, windowId: 1, url: "https://example.com/hidden", active: false }
    ],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => pages.cdp(tabId, method, params)
  });
  pages.attach(sb);
  for (const [key, value] of Object.entries(timing)) sb.eval(`TAB_INDICATOR_TIMING.${key} = ${Number(value)}`);
  t.after(() => {
    pages.dispose();
    sb.dispose();
  });
  return { sb, pages };
}

async function command(sb, req) {
  const { response } = await sb.request({ type: "request", id: nextId(), ...req });
  assert.equal(response.ok, true, JSON.stringify(response.error));
  return response;
}

const observe = (sb, tabId, extra = {}) => command(sb, { command: "observe", tabId, ...extra });
const hasMode = (page, mode) => page.part("frame")?.className.split(" ").includes(mode);
const stopRequests = (sb) => sb.sent.filter((f) => f.type === "stop_requested");
const indicator = (sb, tabId) => JSON.parse(sb.eval(
  `JSON.stringify(state.tabSessions.get(${tabId})?.tabIndicator || null, (key, value) => key.endsWith("Timer") ? undefined : value)`
));

function holdActWaitStep(sb) {
  sb.eval("sleepCancellable = () => new Promise((resolve) => { globalThis.releaseActWaitStep = resolve; });");
  return () => waitFor(() => sb.eval("typeof releaseActWaitStep === 'function'"), "first step to start");
}

test("a controlled tab the user sees gets the agent pill, in a closed shadow root outside <body>", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");

  const host = page.host;
  assert.equal(host.parentNode, page.document.documentElement, "a child of <html>, not of <body>");
  assert.equal(page.document.body.contains(host), false);
  assert.equal(host.shadow.mode, "closed");
  assert.equal(host.shadowRoot, null, "page scripts cannot reach inside");
  assert.equal(host.getAttribute("aria-hidden"), "true");
  const style = host.getAttribute("style");
  assert.match(style, /position: fixed !important/);
  assert.match(style, /z-index: 2147483647 !important/);
  assert.match(style, /pointer-events: none !important/);
  assert.equal(host.getAttribute("popover"), "manual");
  assert.equal(host.popoverOpen, true, "in the top layer");
  assert.equal(page.text, DEFAULT_AGENT_LABEL);
  assert.equal(hasMode(page, "idle"), true);
  const stop = page.part("stop");
  assert.equal(stop.textContent, "Stop");
  assert.equal(stop.hasAttribute("hidden"), false);
  assert.equal(stop.getAttribute("tabindex"), "-1", "not reachable with Tab");
  // Main-world DOM queries (what observe's walk uses) find no part of it.
  assert.equal(page.document.querySelectorAll("button").length, 0);
  assert.equal(page.document.body.querySelectorAll("usemac-tab-indicator").length, 0);

  // The binding exists only in the "usemac" world.
  const bindings = sb.callsTo("debugger.sendCommand").filter((c) => c.args[1] === "Runtime.addBinding");
  assert.equal(bindings.length, 1);
  assert.deepEqual(indicator(sb, VISIBLE).pill, { x: PILL_RECT.left, y: PILL_RECT.top, width: PILL_RECT.width, height: PILL_RECT.height });
});

test("the pill renders transparent SVG marks and updates identity for each command", async (t) => {
  const { sb, pages } = withSandbox(t);
  sb.chrome.i18n = { getUILanguage: () => "pt-BR" };
  const page = pages.page(VISIBLE);
  await observe(sb, VISIBLE, { agentName: "Codex" });
  await waitFor(() => page.shown && page.text === "Codex", "the Codex identity");
  const frame = page.part("frame");
  const icon = page.part("agent-icon");
  assert.equal(frame.getAttribute("data-brand"), "openai");
  assert.equal(icon.querySelector("svg").namespaceURI, "http://www.w3.org/2000/svg");
  assert.equal(icon.querySelector("svg").children.length, 1, "only the glyph path");
  assert.equal(page.part("stop").textContent, "Parar");
  assert.equal(page.part("resume").textContent, "Retomar");
  assert.equal(page.part("resume").hasAttribute("hidden"), true);

  await observe(sb, VISIBLE, { agentName: "Claude Code" });
  await waitFor(() => page.text === "Claude Code", "the Claude identity");
  assert.equal(frame.getAttribute("data-brand"), "claude");
  assert.equal(icon.querySelectorAll("svg").length, 1, "the new icon replaces the old one");

  await observe(sb, VISIBLE, { agentName: "Local <agent>" });
  await waitFor(() => page.text === "Local <agent>", "the generic identity");
  assert.equal(frame.getAttribute("data-brand"), "generic");
  assert.equal(page.part("text").children.length, 0, "agent names are plain text");

  await observe(sb, VISIBLE);
  await waitFor(() => page.text === DEFAULT_AGENT_LABEL, "the fallback identity");
});

test("a controlled tab in the background is left alone until the user switches to it", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, HIDDEN);
  await sleep(80);
  assert.equal(pages.page(HIDDEN).host, null, "nothing drawn into a page the user cannot see");
  assert.equal(pages.page(HIDDEN).calls.length, 0);

  sb.activateTab(HIDDEN);
  const elapsed = await waitFor(() => pages.page(HIDDEN).shown, "the indicator to show", 200);
  assert.ok(elapsed <= 200, `shown within 200 ms (took ${elapsed} ms)`);
  assert.equal(pages.page(VISIBLE).host, null, "a tab the agent never used gets nothing");
});

test("switching away or minimizing hides it, and coming back shows it again", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");

  sb.activateTab(HIDDEN);
  await waitFor(() => !page.shown, "the indicator to hide");
  assert.ok(page.host, "kept in the page, hidden");

  sb.activateTab(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show again");

  sb.setWindowState(1, "minimized");
  await waitFor(() => !page.shown, "hidden in a minimized window");
  sb.setWindowState(1, "normal");
  await waitFor(() => page.shown, "shown in the restored window");
});

test("a navigation draws it again into the new document", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const firstDocument = page.document;

  pages.navigate(VISIBLE);
  assert.notEqual(page.document, firstDocument);
  await waitFor(() => page.shown, "the indicator in the new document");
  assert.equal(page.text, DEFAULT_AGENT_LABEL);
  assert.equal(hasMode(page, "idle"), true);
  const worlds = sb.callsTo("debugger.sendCommand").filter((c) => c.args[0] === VISIBLE && c.args[1] === "Page.createIsolatedWorld");
  assert.equal(worlds.length, 2, "one isolated world per document");
});

test("the page removing the host gets it back", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const host = page.host;

  host.remove();
  assert.equal(host.isConnected, false);
  await waitFor(() => host.isConnected, "the host to be put back");
  assert.equal(page.shown, true);
});

test("task_complete (tab_control ended) removes it, except on tabs other tasks still own", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");

  await sb.deliver({ type: "tab_control", state: "ended", keepTabIds: [VISIBLE] });
  await sleep(60);
  assert.equal(page.shown, true, "kept: another running task owns the tab");

  await sb.deliver({ type: "tab_control", state: "ended", keepTabIds: [] });
  await waitFor(() => page.host === null, "the indicator to be removed");
  assert.equal(indicator(sb, VISIBLE).controlled, false);

  // The next agent command on the tab brings it back.
  await observe(sb, VISIBLE);
  await waitFor(() => page.shown, "the indicator for the next task");
});

test("the kill switch shows Stopped before the debugger goes, then the page removes it", async (t) => {
  const { sb, pages } = withSandbox(t, { timing: { stoppedLingerMs: 1000 } });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");

  // What tripping the kill switch sends: tab_control "stopped", then cancel for every tab.
  await sb.deliver({ type: "tab_control", state: "stopped" });
  await sb.deliver({ type: "cancel", tabId: null });
  await waitFor(() => !sb.attached.has(VISIBLE), "the debugger to detach");

  assert.equal(page.text, "Stopped");
  assert.equal(page.part("stop").hasAttribute("hidden"), true, "no Stop button");
  assert.match(page.part("frame").className, /stopped/);
  assert.equal(page.shown, true, "still on screen for its linger");
  assert.equal(page.part("frame").style.props["--lease"], "1000ms", "its lease hides it without the extension");
  await waitFor(() => page.host === null, "the page script to remove it", 2500);
});

test("Pause shows Stopped, then the indicator goes away and comes back with the next command", async (t) => {
  const { sb, pages } = withSandbox(t, { timing: { stoppedLingerMs: 300 } });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");

  await sb.deliver({ type: "tab_control", state: "stopped" });
  await waitFor(() => page.text === "Stopped", "Stopped");
  assert.equal(sb.attached.has(VISIBLE), true, "Pause does not detach");

  await waitFor(() => page.host === null, "the indicator to go away", 1500);
  await observe(sb, VISIBLE);
  await waitFor(() => page.shown && hasMode(page, "idle"), "the indicator after the command");
});

test("cursor events leave the pill on its current operation status", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown && hasMode(page, "idle"), "the idle indicator");
  const waitForStep = holdActWaitStep(sb);
  const pending = command(sb, {
    command: "act", tabId: VISIBLE, returnObservation: false, steps: [{ action: "wait", ms: 1 }]
  });
  await waitForStep();
  await waitFor(() => hasMode(page, "active"), "the active indicator");
  sb.call("emitCursor", VISIBLE, 100, 300, "click", "Clicking Save");
  await sleep(20);
  assert.equal(hasMode(page, "active"), true);
  assert.equal(page.text, DEFAULT_AGENT_LABEL);
  assert.ok(sb.sent.some((message) => message.type === "cursor" && message.phase === "click"));
  sb.eval("releaseActWaitStep()");
  await pending;
  await waitFor(() => hasMode(page, "idle"), "the operation to end");
});

test("Stop reports stop_requested for a trusted click only", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const stop = page.part("stop");

  const scripted = stop.dispatch("click", { isTrusted: false });
  const keyboard = stop.dispatch("click", { detail: 0 });
  await sleep(30);
  assert.equal(stopRequests(sb).length, 0, "a script or a keyboard press does not stop the agent");
  assert.equal(scripted.reachedPage, false, "clicks on the pill never reach the page");
  assert.equal(keyboard.reachedPage, false);

  // A binding call that does not carry this tab's token is ignored.
  sb.debuggerEvent(VISIBLE, "Runtime.bindingCalled", {
    name: "__usemacTabIndicatorStop",
    payload: JSON.stringify({ token: "forged" }),
    executionContextId: page.world.id
  });
  await sleep(30);
  assert.equal(stopRequests(sb).length, 0);

  const mousedown = stop.dispatch("mousedown");
  assert.equal(mousedown.defaultPrevented, true, "pressing it does not move the page's focus");
  stop.dispatch("click");
  await waitFor(() => stopRequests(sb).length === 1, "stop_requested");
  assert.deepEqual(stopRequests(sb)[0], { type: "stop_requested", tabId: VISIBLE });
});

test("agent screenshots never show it: it is hidden while observe, act and screenshot capture", async (t) => {
  const shownAtCapture = [];
  const { sb, pages } = withSandbox(t, {
    fallback: (tabId, method, params, fakePages) => {
      if (method === "Page.captureScreenshot" && tabId === VISIBLE) {
        shownAtCapture.push(fakePages.page(VISIBLE).shown);
        return { data: JPEG };
      }
      return undefined;
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  shownAtCapture.length = 0;

  await command(sb, { command: "screenshot", tabId: VISIBLE });
  await observe(sb, VISIBLE, { includeScreenshot: true });
  await command(sb, { command: "act", tabId: VISIBLE, returnObservation: false, includeScreenshot: true, steps: [{ action: "wait", ms: 10 }] });

  const agentCaptures = page.calls.filter((c) => c?.op === "capture" && c.hidden === true).length;
  assert.ok(agentCaptures >= 3, "each agent capture hid the indicator first");
  assert.ok(shownAtCapture.filter((shown) => shown === false).length >= 3, JSON.stringify(shownAtCapture));
  await waitFor(() => page.shown, "the indicator to come back after the captures");
});

test("frames that show the indicator are flagged, so the app's vision does not reuse them", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, HIDDEN);
  await observe(sb, VISIBLE);
  await waitFor(() => pages.page(VISIBLE).shown, "the indicator to show");

  sb.debuggerEvent(VISIBLE, "Page.screencastFrame", { data: JPEG, sessionId: 1 });
  sb.debuggerEvent(HIDDEN, "Page.screencastFrame", { data: JPEG, sessionId: 2 });
  const frames = sb.sent.filter((f) => f.type === "frame");
  assert.equal(frames.filter((f) => f.tabId === VISIBLE).at(-1).indicator, true);
  assert.equal("indicator" in frames.filter((f) => f.tabId === HIDDEN).at(-1), false);
});

test("live preview streams directly without hiding or blinking the visible tab pill, while still flagging frames for vision", async (t) => {
  const { sb, pages } = withSandbox(t, {
    fallback(tabId, method, _params, fakePages) {
      if (method === "Page.captureScreenshot") return { data: fakePages.page(tabId).shown ? "painted" : "clean" };
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown && sb.eval("!state.tabSessions.get(31).captureInFlight"), "the indicator to show");
  const captureHidesBefore = page.calls.filter((c) => c?.op === "capture" && c.hidden === true).length;

  const requestId = "preview-test";
  sb.eval(`state.tabSessions.get(${VISIBLE}).lastFrameAt = 0; state.tabSessions.get(${VISIBLE}).lastScreencastEmitAt = 0;`);
  const session = sb.call("startTabActivity", VISIBLE, requestId);
  const preview = () => sb.sent.filter((frame) => frame.type === "frame" && frame.requestId === requestId);

  // Screencast frames on a visible tab forward directly without calling withTabIndicatorHidden or blinking the pill,
  // while SW-side throttling caps rapid bursts and still acks every frame promptly.
  sb.debuggerEvent(VISIBLE, "Page.screencastFrame", {
    data: "cast-1", sessionId: 1, metadata: { timestamp: Date.now() / 1000 }
  });
  sb.debuggerEvent(VISIBLE, "Page.screencastFrame", {
    data: "cast-burst", sessionId: 2, metadata: { timestamp: Date.now() / 1000 }
  });
  await sleep(170);
  sb.debuggerEvent(VISIBLE, "Page.screencastFrame", {
    data: "cast-2", sessionId: 3, metadata: { timestamp: Date.now() / 1000 }
  });
  const castFrames = preview().filter((f) => f.jpegBase64.startsWith("cast-"));
  assert.deepEqual(castFrames.map((f) => f.jpegBase64), ["cast-1", "cast-2"]);
  assert.ok(castFrames.every((frame) => frame.indicator === true));

  // Ending activity emits one preview frame without hiding/blinking the pill (throttled when recent).
  sb.eval(`state.tabSessions.get(${VISIBLE}).lastFrameAt = 0; state.tabSessions.get(${VISIBLE}).lastPreviewRequestId = null;`);
  sb.call("endTabActivity", session, requestId);
  await waitFor(() => preview().some((f) => f.jpegBase64 === "painted") && page.shown, "an end-of-activity frame while pill stays visible");
  const endFrame = preview().find((f) => f.jpegBase64 === "painted");
  assert.equal(endFrame.indicator, true, "flagged so agent vision never reuses a frame with the pill");
  const captureHidesAfter = page.calls.filter((c) => c?.op === "capture" && c.hidden === true).length;
  assert.equal(captureHidesAfter, captureHidesBefore, "live preview never hides or blinks the pill");
  assert.equal(page.shown, true);
});

test("an agent capture during an in-flight render waits for the pill and hides it", async (t) => {
  const shownAtCapture = [];
  const { sb, pages } = withSandbox(t, {
    fallback: (tabId, method, _params, fakePages) => {
      if (method === "Page.captureScreenshot" && tabId === VISIBLE) {
        shownAtCapture.push(fakePages.page(VISIBLE).shown);
        return { data: JPEG };
      }
      return undefined;
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  await sb.deliver({ type: "tab_control", state: "ended", tabId: VISIBLE, reason: "idle" });
  await waitFor(() => page.host === null && !indicator(sb, VISIBLE).shown, "the idle end to remove the pill");

  // The page paints the pill as soon as the render reaches it, but its report comes back late (a busy page).
  sb.eval(`
    const __origCall = callTabIndicatorPage;
    callTabIndicatorPage = async (tabId, session, cmd, opts) => {
      const result = await __origCall(tabId, session, cmd, opts);
      if (cmd?.op === "render") await new Promise((resolve) => setTimeout(resolve, 60));
      return result;
    };
  `);
  shownAtCapture.length = 0;
  await observe(sb, VISIBLE, { includeScreenshot: true });
  assert.ok(shownAtCapture.length >= 1, "observe captured a screenshot");
  assert.deepEqual(shownAtCapture.filter((shown) => shown === true), [], JSON.stringify(shownAtCapture));
  await waitFor(() => page.shown, "the indicator to come back after the capture");
});

test("frames count as showing the indicator while a removal is in flight and for the grace window after it lands", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const flag = () => sb.eval(`tabIndicatorFrameFlag(${VISIBLE})`);

  // A slow page: the removal takes longer than the grace window to reach it.
  sb.eval(`
    const __origCall = callTabIndicatorPage;
    callTabIndicatorPage = async (tabId, session, cmd, opts) => {
      if (cmd?.op === "remove") await new Promise((resolve) => setTimeout(resolve, 350));
      return __origCall(tabId, session, cmd, opts);
    };
  `);
  await sb.deliver({ type: "tab_control", state: "ended", tabId: VISIBLE, reason: "idle" });
  await waitFor(() => sb.eval(`state.tabSessions.get(${VISIBLE}).tabIndicator.renderInFlight`), "the removal to start");
  await sleep(300);
  assert.equal(page.shown, true, "the pill is still on the page");
  assert.equal(flag(), true, "flagged while the removal has not landed");

  await waitFor(() => page.host === null, "the removal to land");
  assert.equal(flag(), true, "flagged during the grace window after the removal");
  await sleep(300);
  assert.equal(flag(), undefined, "plain once the grace window has passed");
});

test("targeted idle tab_control ended removes only that tab's pill and stops its pump without touching active commands or other tabs", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  await observe(sb, HIDDEN);
  const visiblePage = pages.page(VISIBLE);
  await waitFor(() => visiblePage.shown, "the visible indicator to show");
  assert.equal(sb.eval(`Boolean(state.tabSessions.get(${HIDDEN})?.capturePumpTimer)`), true);

  // Targeted idle end on HIDDEN stops its background pump and control without disturbing VISIBLE.
  await sb.deliver({ type: "tab_control", state: "ended", tabId: HIDDEN, reason: "idle" });
  await waitFor(() => !indicator(sb, HIDDEN).controlled, "hidden tab control to end");
  assert.equal(sb.eval(`Boolean(state.tabSessions.get(${HIDDEN})?.capturePumpTimer)`), false);
  assert.equal(sb.attached.has(HIDDEN), true, "debugger stays attached for fast follow-ups");
  assert.equal(visiblePage.shown, true, "other tabs keep their indicator");

  // While a command is actively executing on VISIBLE, a racing idle end is ignored.
  const waitForStep = holdActWaitStep(sb);
  const pending = command(sb, {
    command: "act", tabId: VISIBLE, returnObservation: false, steps: [{ action: "wait", ms: 1 }]
  });
  await waitForStep();
  await sb.deliver({ type: "tab_control", state: "ended", tabId: VISIBLE, reason: "idle" });
  await sleep(30);
  assert.equal(visiblePage.shown, true, "active operation ignores stale idle end");
  sb.eval("releaseActWaitStep()");
  await pending;

  // Once idle, targeted idle end removes VISIBLE's pill without detaching the debugger.
  await sb.deliver({ type: "tab_control", state: "ended", tabId: VISIBLE, reason: "idle" });
  await waitFor(() => visiblePage.host === null, "visible pill removed on idle");
  assert.equal(sb.attached.has(VISIBLE), true, "debugger stays warm");

  // A new command on HIDDEN resumes both control and its capture pump.
  await observe(sb, HIDDEN);
  assert.equal(indicator(sb, HIDDEN).controlled, true);
  assert.equal(sb.eval(`Boolean(state.tabSessions.get(${HIDDEN})?.capturePumpTimer)`), true);
});

test("heartbeat survives a transient CDP timeout without dropping the pill", async (t) => {
  let dropRenderOnce = false;
  const { sb, pages } = withSandbox(t, {
    timing: { leaseMs: 1200, heartbeatMs: 120, cdpTimeoutMs: 40 },
    fallback() {
      return undefined;
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");

  // Simulate one failed/timed-out render call on a busy page.
  const originalCall = sb.eval("callTabIndicatorPage");
  sb.eval(`
    const __origCall = callTabIndicatorPage;
    let __failedOnce = false;
    callTabIndicatorPage = async (tabId, session, cmd, opts) => {
      if (!__failedOnce && cmd?.op === "render") {
        __failedOnce = true;
        return null;
      }
      return __origCall(tabId, session, cmd, opts);
    };
  `);
  await sleep(400);
  assert.equal(page.shown, true, "pill stays mounted and renewed across a transient timeout");
  assert.equal(Boolean(sb.eval("tabIndicatorHeartbeat")), true, "heartbeat kept running");
  assert.ok(originalCall !== undefined);
  void dropRenderOnce;
});

test("the agent's own pointer passes through the pill to the page", async (t) => {
  const inertAtPress = [];
  const { sb, pages } = withSandbox(t, {
    timing: { pointerGraceMs: 300 },
    fallback: (tabId, method, params, fakePages) => {
      if (method === "Input.dispatchMouseEvent" && params.type === "mousePressed") {
        inertAtPress.push(/inert/.test(fakePages.page(tabId).part("frame")?.className || ""));
      }
      return undefined;
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");

  // A click on the page somewhere else leaves the pill alone.
  await command(sb, { command: "act", tabId: VISIBLE, returnObservation: false, steps: [{ action: "click", x: 200, y: 500 }] });
  // A click where the pill is goes to the page under it.
  const x = PILL_RECT.left + PILL_RECT.width / 2;
  const y = PILL_RECT.top + PILL_RECT.height / 2;
  await command(sb, { command: "act", tabId: VISIBLE, returnObservation: false, steps: [{ action: "click", x, y }] });
  assert.deepEqual(inertAtPress, [false, true]);

  // While it passes pointers through, Stop does nothing.
  page.part("stop").dispatch("click");
  await sleep(30);
  assert.equal(stopRequests(sb).length, 0);

  await waitFor(() => !/inert/.test(page.part("frame").className), "the pill to take pointers again", 1500);
  page.part("stop").dispatch("click");
  await waitFor(() => stopRequests(sb).length === 1, "stop_requested");
});

test("releasing the tab or its idle timeout removes it (no Stopped pill)", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");

  await sb.call("stopStreamingAndDetach", VISIBLE, true, "idle");
  assert.equal(page.host, null, "removed before the debugger detached");
  assert.equal(sb.attached.has(VISIBLE), false);
});

test("without renewals the page script hides itself (lease)", async (t) => {
  const { sb, pages } = withSandbox(t, { timing: { leaseMs: 1000, heartbeatMs: 60000 } });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const frame = page.part("frame");
  assert.equal(frame.style.props["--lease"], "1000ms");
  assert.match(frame.getAttribute("data-lease"), /^[ab]$/, "the CSS lease animation runs");

  // The debugger goes away without a word (the user cancelled Chrome's debugging bar).
  sb.attached.delete(VISIBLE);
  sb.chrome.debugger.onDetach.emit({ tabId: VISIBLE }, "canceled_by_user");
  await waitFor(() => page.host === null, "the page script to remove it", 2500);
});

test("idle input arms the guard and Resume appears only when the next action is blocked", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const resume = page.part("resume");
  assert.equal(resume.hasAttribute("hidden"), true);
  page.document.body.dispatch("input", { isTrusted: false });
  page.part("stop").dispatch("pointerdown");
  assert.equal(indicator(sb, VISIBLE).userPaused, false);

  page.document.body.dispatch("keydown");
  assert.equal(indicator(sb, VISIBLE).userPaused, true);
  assert.equal(page.text, DEFAULT_AGENT_LABEL);
  assert.equal(hasMode(page, "idle"), true);
  assert.equal(resume.hasAttribute("hidden"), true);
  const firstMessage = sb.sent.length;
  const pending = command(sb, {
    command: "act", tabId: VISIBLE, returnObservation: false,
    steps: [{ action: "click", x: 100, y: 300 }]
  });
  await waitFor(() => hasMode(page, "user_paused"), "user paused pill");
  assert.match(page.part("frame").className, /user_paused/);
  assert.equal(resume.textContent, "Resume");
  assert.equal(resume.hasAttribute("hidden"), false);
  assert.equal(page.part("stop").hasAttribute("hidden"), false);
  resume.dispatch("click", { isTrusted: false });
  resume.dispatch("click", { detail: 0 });
  assert.equal(indicator(sb, VISIBLE).userPaused, true);

  resume.dispatch("click");
  await pending;
  await waitFor(() => hasMode(page, "idle"), "the pill after resuming");
  assert.equal(resume.hasAttribute("hidden"), true);
  const activity = sb.sent.slice(firstMessage).filter(({ type }) => type === "tab_activity");
  assert.deepEqual(Array.from(activity, ({ state }) => state), ["started", "blocked", "resumed", "ended"]);
  assert.equal(new Set(activity.map(({ requestId }) => requestId)).size, 1);
  await sb.deliver({ type: "tab_control", state: "ended" });
  await waitFor(() => page.host === null, "pill removal");
  for (const type of ["pointerdown", "mousedown", "keydown", "input"]) {
    assert.equal(page.document.captureListeners.get(type).size, 0, `${type} listener removed`);
  }
});

test("browser_act waits between steps until the user clicks Resume", async (t) => {
  let pressed = 0;
  const { sb, pages } = withSandbox(t, {
    fallback: (_, method, params) => {
      if (method === "Input.dispatchMouseEvent" && params.type === "mousePressed") pressed++;
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const waitForFirstStep = holdActWaitStep(sb);
  const pending = command(sb, {
    command: "act", tabId: VISIBLE, returnObservation: false,
    steps: [{ action: "wait", ms: 1 }, { action: "click", x: 100, y: 300 }]
  });
  await waitForFirstStep();
  page.document.body.dispatch("pointerdown");
  sb.eval("releaseActWaitStep()");
  await waitFor(() => indicator(sb, VISIBLE).userPausedWaiters.length === 1, "second step blocked");
  await waitFor(() => hasMode(page, "user_paused"), "blocked pill to render");
  assert.equal(page.text, DEFAULT_AGENT_LABEL);
  assert.equal(pressed, 0);

  page.part("resume").dispatch("click");
  const response = await pending;
  assert.equal(response.actionResult.success, true);
  assert.equal(pressed, 1);
  assert.equal(indicator(sb, VISIBLE).userPausedWaiters.length, 0);
});

test("trusted DOM events from CDP input and its grace window do not pause the agent", async (t) => {
  let trustedInput = 0;
  const { sb, pages } = withSandbox(t, {
    fallback(tabId, method, params, pages) {
      if (method === "Input.insertText" || (method === "Input.dispatchMouseEvent" && params.type === "mousePressed")) {
        const ind = indicator(sb, VISIBLE);
        assert.ok((method === "Input.insertText" ? ind.agentKeyboardDepth : ind.agentPointerDepth) > 0);
        pages.page(tabId).document.body.dispatch(method === "Input.insertText" ? "input" : "pointerdown");
        trustedInput++;
      }
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const response = await command(sb, {
    command: "act", tabId: VISIBLE, returnObservation: false,
    steps: [{ action: "click", x: 100, y: 300 }, { action: "type", text: "hello" }]
  });
  assert.equal(response.actionResult.success, true, JSON.stringify(response.actionResult.stepResults));
  assert.equal(trustedInput, 2);
  const { token, agentKeyboardDepth, agentPointerDepth, suppressKeyboardUntil } = indicator(sb, VISIBLE);
  assert.equal(agentKeyboardDepth, 0);
  assert.equal(agentPointerDepth, 0);
  assert.equal(sb.eval("TAB_INDICATOR_TIMING.agentInputGraceMs"), 80);
  assert.ok(Date.now() < suppressKeyboardUntil);
  sb.debuggerEvent(VISIBLE, "Runtime.bindingCalled", {
    name: "__usemacTabIndicatorStop", executionContextId: page.world.id,
    payload: JSON.stringify({ token, action: "user_input", eventType: "input" })
  });
  assert.equal(indicator(sb, VISIBLE).userPaused, false, "a delayed binding event was also suppressed");
  await waitFor(() => Date.now() >= suppressKeyboardUntil, "input grace to expire");
  page.document.body.dispatch("input");
  assert.equal(indicator(sb, VISIBLE).userPaused, true, "input guard still works after grace");
  assert.equal(page.part("resume").hasAttribute("hidden"), true, "idle safety must not show a blocked operation");
});

test("WebSocket teardown cancels paused batches before a late Resume", async (t) => {
  for (const [name, drop] of [
    ["socket close", "state.ws.onclose()"],
    ["key mismatch", "enterKeyMismatch(state.ws)"],
    ["forced reconnect", "connectWS(true)"],
    ["keepalive replacing a closing socket", "state.ws.readyState = WebSocket.CLOSING; ensureConnected()"]
  ]) {
    await t.test(name, async (t) => {
      let presses = 0;
      const { sb, pages } = withSandbox(t, {
        fallback: (_, method, params) => {
          if (method === "Input.dispatchMouseEvent" && params.type === "mousePressed") presses++;
        }
      });
      await observe(sb, VISIBLE);
      const page = pages.page(VISIBLE);
      await waitFor(() => page.shown, "the indicator to show");
      page.document.body.dispatch("keydown");
      const { token, contextId } = indicator(sb, VISIBLE);
      const start = () => sb.deliver({
        type: "request", command: "act", id: nextId(), tabId: VISIBLE, returnObservation: false,
        steps: [{ action: "click", x: 100, y: 300 }]
      });
      await start();
      await waitFor(() => indicator(sb, VISIBLE).userPausedWaiters.length === 1 && hasMode(page, "user_paused"), "act blocked");
      const waitingBatch = sb.eval(`state.tabQueues.get(${VISIBLE})`);
      await start();
      await waitFor(() => waitingBatch !== sb.eval(`state.tabQueues.get(${VISIBLE})`), "second batch queued");

      sb.eval(drop);
      assert.equal(indicator(sb, VISIBLE).userPaused, false);
      assert.equal(indicator(sb, VISIBLE).userPausedWaiters.length, 0);
      await waitFor(() => !sb.attached.has(VISIBLE) && page.host === null, "cancelled work detached without Resume");
      assert.equal(presses, 0);

      sb.call("connectWS", true);
      sb.markReady();
      await observe(sb, VISIBLE);
      await waitFor(() => page.shown, "new session's indicator");
      sb.debuggerEvent(VISIBLE, "Runtime.bindingCalled", {
        name: "__usemacTabIndicatorStop", executionContextId: contextId,
        payload: JSON.stringify({ token, action: "resume" })
      });
      const fresh = await command(sb, {
        command: "act", tabId: VISIBLE, returnObservation: false,
        steps: [{ action: "click", x: 300, y: 300 }]
      });
      assert.equal(fresh.actionResult.success, true);
      assert.equal(presses, 1, "only the new session's click ran");
    });
  }
});

test("hover over the pill does not suppress a human key or pointer event", async (t) => {
  let receiveHover;
  const { sb, pages } = withSandbox(t, {
    fallback: (_, method, params) => {
      if (method === "Input.dispatchMouseEvent" && params.type === "mouseMoved") receiveHover?.();
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const hover = () => command(sb, {
    command: "act", tabId: VISIBLE, returnObservation: false,
    steps: [{ action: "hover", x: PILL_RECT.left + 10, y: PILL_RECT.top + 10 }]
  });
  receiveHover = () => page.document.body.dispatch("keydown");
  assert.equal((await hover()).actionResult.success, true);
  assert.equal(indicator(sb, VISIBLE).userPaused, true, "human key during hover arms the guard");
  assert.equal(page.part("resume").hasAttribute("hidden"), true);

  sb.call("resumeTabIndicatorUserPause", VISIBLE);
  receiveHover = null;
  await hover();
  page.document.body.dispatch("pointerdown");
  assert.equal(indicator(sb, VISIBLE).userPaused, true, "human pointer after hover arms the guard");
  assert.equal(page.part("resume").hasAttribute("hidden"), true);
});

test("fillForm pauses between fields after a human pointer event", async (t) => {
  const fields = [];
  const { sb, pages } = withSandbox(t, {
    fallback: (tabId, method, params, pages) => {
      if (method !== "Runtime.evaluate") return;
      const field = params.expression.match(/const f = (\{"selector":"#\w+","value":"\w+"\});/);
      if (!field) return;
      fields.push(JSON.parse(field[1]).selector);
      if (fields.length === 1) pages.page(tabId).document.body.dispatch("pointerdown");
      return { result: { value: { found: true, ok: true, kind: "input" } } };
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const pending = command(sb, {
    command: "act", tabId: VISIBLE, returnObservation: false,
    steps: [{ action: "fillForm", fields: [{ selector: "#given", value: "Ada" }, { selector: "#family", value: "Lovelace" }] }]
  });
  await waitFor(() => indicator(sb, VISIBLE).userPausedWaiters.length === 1 && hasMode(page, "user_paused"), "second field blocked");
  assert.deepEqual(fields, ["#given"]);
  page.part("resume").dispatch("click");
  assert.equal((await pending).actionResult.success, true);
  assert.deepEqual(fields, ["#given", "#family"]);
});

test("scrollUntil pauses between iterations after a human key event", async (t) => {
  let wheels = 0;
  const { sb, pages } = withSandbox(t, {
    fallback(tabId, method, params, pages) {
      if (method === "Input.dispatchMouseEvent" && params.type === "mouseWheel") {
        wheels++;
        if (wheels === 1) pages.page(tabId).document.body.dispatch("keydown");
      }
      if (method !== "Runtime.evaluate") return;
      if (params.expression.includes("found: Boolean(hit), id, scrollX: sx, scrollY: sy")) {
        return { result: { value: { found: wheels === 2, scrollX: 0, scrollY: wheels * 600 } } };
      }
      if (params.expression.startsWith("({") && params.expression.includes("scrollY: window.scrollY")) {
        return { result: { value: { scrollX: 0, scrollY: wheels * 600 } } };
      }
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const pending = command(sb, {
    command: "act", tabId: VISIBLE, returnObservation: false,
    steps: [{ action: "scrollUntil", selector: "#result" }]
  });
  await waitFor(() => indicator(sb, VISIBLE).userPausedWaiters.length === 1 && hasMode(page, "user_paused"), "next scroll blocked");
  assert.equal(wheels, 1);
  page.part("resume").dispatch("click");
  assert.equal((await pending).actionResult.success, true);
  assert.equal(wheels, 2);
});

test("trusted input in same-origin iframes pauses the agent and listeners are removed", async (t) => {
  const { sb, pages } = withSandbox(t);
  const page = pages.page(VISIBLE);
  const child = new FakeDocument();
  const iframe = page.document.createElement("iframe");
  iframe.contentDocument = child;
  page.document.body.appendChild(iframe);
  const crossOrigin = page.document.createElement("iframe");
  Object.defineProperty(crossOrigin, "contentDocument", {
    get() { throw new Error("Cross-origin frame"); }
  });
  page.document.body.appendChild(crossOrigin);

  await observe(sb, VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  child.body.dispatch("keydown", { isTrusted: false });
  assert.equal(indicator(sb, VISIBLE).userPaused, false);
  child.body.dispatch("keydown");
  assert.equal(indicator(sb, VISIBLE).userPaused, true, "input in the iframe arms the guard");
  sb.call("resumeTabIndicatorUserPause", VISIBLE);
  const replacement = new FakeDocument();
  iframe.contentDocument = replacement;
  iframe.dispatch("load");
  replacement.body.dispatch("pointerdown");
  assert.equal(indicator(sb, VISIBLE).userPaused, true, "input in the new iframe document arms the guard");

  await sb.deliver({ type: "tab_control", state: "ended" });
  await waitFor(() => page.host === null, "the indicator to be removed");
  for (const doc of [page.document, child, replacement]) {
    for (const type of ["pointerdown", "mousedown", "keydown", "input", "load"]) {
      assert.equal(doc.captureListeners.get(type).size, 0, `${type} listener removed`);
    }
  }
});

test("browser_open waits for Resume before navigating an existing paused tab", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  page.document.body.dispatch("keydown");
  const url = "https://example.com/next";
  const pending = command(sb, { command: "open", tabId: VISIBLE, url, stream: false });
  await waitFor(() => indicator(sb, VISIBLE).userPausedWaiters.length === 1 && hasMode(page, "user_paused"), "navigation blocked");
  assert.equal(sb.callsTo("tabs.update").length, 0);
  page.part("resume").dispatch("click");
  const response = await pending;
  assert.equal(response.createdTab, false);
  assert.equal(sb.tabs.get(VISIBLE).url, url);
});

test("browser_open waits for Resume before auto-dismissing an overlay", async (t) => {
  let presses = 0;
  const { sb, pages } = withSandbox(t, {
    fallback: (_, method, params) => {
      if (method === "Input.dispatchMouseEvent" && params.type === "mousePressed") presses++;
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  sb.eval(`
    const originalObserveTab = observeTab;
    observeTab = async (...args) => {
      const result = await originalObserveTab(...args);
      if (!globalThis.releaseOverlayObservation) {
        await new Promise((resolve) => { globalThis.releaseOverlayObservation = resolve; });
        result.overlayHighConfidence = true;
        result.snapshot = { pageState: { blockingOverlay: { closeX: 100, closeY: 300 } } };
      }
      return result;
    };
  `);
  const pending = command(sb, {
    command: "open", tabId: VISIBLE, url: "https://example.com/next", stream: false, autoDismissOverlays: true
  });
  await waitFor(() => sb.eval("typeof releaseOverlayObservation === 'function'"), "overlay observation held");
  page.document.body.dispatch("keydown");
  sb.eval("releaseOverlayObservation()");
  await waitFor(() => indicator(sb, VISIBLE).userPausedWaiters.length === 1 && hasMode(page, "user_paused"), "overlay click blocked");
  assert.equal(presses, 0);
  page.part("resume").dispatch("click");
  await pending;
  assert.equal(presses, 1);
});

test("Stop cancels a waiting browser_act without executing its blocked step", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  page.document.body.dispatch("mousedown");
  const pending = sb.request({
    command: "act", id: nextId(), tabId: VISIBLE, returnObservation: false,
    steps: [{ action: "click", x: 100, y: 300 }]
  });
  await waitFor(() => indicator(sb, VISIBLE).userPausedWaiters.length === 1 && hasMode(page, "user_paused"), "act blocked");
  page.part("stop").dispatch("click");
  assert.deepEqual(stopRequests(sb), [{ type: "stop_requested", tabId: VISIBLE }]);
  const { response } = await pending;
  assert.equal(response.error?.code, "CANCELLED");
  assert.equal(response.actionResult.stepResults[0].mechanism, "cancelled");
  assert.ok(!sb.callsTo("debugger.sendCommand").some(({ args }) => args[1] === "Input.dispatchMouseEvent"));
});

test("tab_control stopped and ended clear the pause and release waiters", async (t) => {
  for (const state of ["stopped", "ended"]) {
    const { sb, pages } = withSandbox(t);
    await observe(sb, VISIBLE);
    const page = pages.page(VISIBLE);
    await waitFor(() => page.shown, "the indicator to show");
    page.document.body.dispatch("keydown");
    const pending = sb.request({
      command: "act", id: nextId(), tabId: VISIBLE, returnObservation: false, steps: [{ action: "wait", ms: 1 }]
    });
    await waitFor(() => indicator(sb, VISIBLE).userPausedWaiters.length === 1, "act blocked");
    if (state === "ended") {
      await sb.deliver({ type: "tab_control", state, keepTabIds: [VISIBLE] });
      assert.equal(indicator(sb, VISIBLE).userPausedWaiters.length, 1, "another task still owns the paused tab");
    }
    await sb.deliver({ type: "tab_control", state });
    assert.equal((await pending).response.error?.code, "CANCELLED");
    const ind = indicator(sb, VISIBLE);
    assert.equal(ind.userPaused, false);
    assert.equal(ind.userPausedWaiters.length, 0);
    await waitFor(() => state === "stopped" ? page.text === "Stopped" : page.host === null, "final pill state");
  }
});

test("ending control after user input also blocks the next step of a batch still in flight", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const waitForFirstStep = holdActWaitStep(sb);
  const pending = sb.request({
    command: "act", id: nextId(), tabId: VISIBLE, returnObservation: false,
    steps: [{ action: "wait", ms: 1 }, { action: "click", x: 100, y: 300 }]
  });
  await waitForFirstStep();
  page.document.body.dispatch("keydown");
  assert.equal(indicator(sb, VISIBLE).userPaused, true);
  assert.equal(page.part("resume").hasAttribute("hidden"), true);
  assert.equal(indicator(sb, VISIBLE).userPausedWaiters.length, 0, "the current step is still running");
  await sb.deliver({ type: "tab_control", state: "ended" });
  sb.eval("releaseActWaitStep()");
  const { response } = await pending;
  assert.equal(response.error?.code, "CANCELLED");
  assert.equal(response.actionResult.stepResults[1].mechanism, "cancelled");
  assert.ok(!sb.callsTo("debugger.sendCommand").some(({ args }) => args[1] === "Input.dispatchMouseEvent"));
});

test("request cancellation and explicit detach cannot strand a paused action", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  page.document.body.dispatch("pointerdown");
  const start = (id) => sb.request({
    command: "act", id, tabId: VISIBLE, returnObservation: false, steps: [{ action: "wait", ms: 1 }]
  });
  const id = nextId();
  const first = start(id);
  await waitFor(() => indicator(sb, VISIBLE).userPausedWaiters.length === 1, "first act blocked");
  await sb.deliver({ type: "cancel", requestId: id });
  assert.equal((await first).response.error?.code, "CANCELLED");
  assert.equal(indicator(sb, VISIBLE).userPausedWaiters.length, 0);
  assert.equal(indicator(sb, VISIBLE).userPaused, true, "request-only cancellation does not resume the tab");

  const second = start(nextId());
  await waitFor(() => indicator(sb, VISIBLE).userPausedWaiters.length === 1, "another act blocked");
  await command(sb, { command: "stop_stream", tabId: VISIBLE });
  assert.equal((await second).response.error?.code, "CANCELLED");
  assert.equal(page.host, null);
});

test("private handoff shows the Your turn pill with Done and Cancel, ignores user input, acknowledges but never forwards private frames", async (t) => {
  let releaseCapture;
  let holdCapture = false;
  const { sb, pages } = withSandbox(t, {
    fallback(_tabId, method, params) {
      if (holdCapture && method === "Page.captureScreenshot" && params.optimizeForSpeed) {
        return new Promise((resolve) => { releaseCapture = () => resolve({ data: "before-handoff" }); });
      }
    }
  });
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown && sb.eval("!state.tabSessions.get(31).captureInFlight"), "initial preview to settle");
  holdCapture = true;
  const inFlight = sb.call("captureAndEmitFrame", VISIBLE);
  await waitFor(() => Boolean(releaseCapture), "capture to start");

  await sb.deliver({ type: "tab_control", state: "human_handoff", tabId: VISIBLE, title: "Enter the SMS code" });
  await waitFor(() => page.part("text").textContent === "· Enter the SMS code", "private handoff pill");
  assert.match(page.part("frame").className, /human_handoff/);
  assert.equal(page.part("lead").hasAttribute("hidden"), false);
  assert.equal(page.part("lead").textContent, "Your turn");
  assert.equal(page.part("done").hasAttribute("hidden"), false);
  assert.equal(page.part("stop").textContent, "Cancel");
  assert.equal(page.part("stop").hasAttribute("hidden"), false);
  assert.equal(page.part("resume").hasAttribute("hidden"), true);
  assert.equal(page.part("human-step").hasAttribute("hidden"), true);
  assert.equal(sb.eval("state.tabSessions.get(31).idleTimer"), null);
  page.document.body.dispatch("keydown", { key: "a" });
  // Even a valid isolated-world indicator binding cannot enter user-paused mode during a handoff.
  const ind = indicator(sb, VISIBLE);
  sb.debuggerEvent(VISIBLE, "Runtime.bindingCalled", {
    name: "__usemacTabIndicatorStop", executionContextId: ind.contextId,
    payload: JSON.stringify({ token: ind.token, action: "user_input", eventType: "keydown" })
  });
  assert.equal(indicator(sb, VISIBLE).userPaused, false);
  const frameCount = sb.sent.filter((msg) => msg.type === "frame").length;
  const captureCount = sb.callsTo("debugger.sendCommand").filter(({ args }) => args[1] === "Page.captureScreenshot").length;
  sb.debuggerEvent(VISIBLE, "Page.screencastFrame", { data: "private", sessionId: 71 });
  assert.ok(sb.callsTo("debugger.sendCommand").some(({ args }) => args[1] === "Page.screencastFrameAck" && args[2].sessionId === 71));
  await sb.call("captureAndEmitFrame", VISIBLE);
  assert.equal(sb.callsTo("debugger.sendCommand").filter(({ args }) => args[1] === "Page.captureScreenshot").length, captureCount);
  assert.equal(sb.sent.filter((msg) => msg.type === "frame").length, frameCount);

  await sb.deliver({ type: "tab_control", state: "handoff_ended", tabId: VISIBLE });
  await waitFor(() => hasMode(page, "idle"), "idle pill");
  holdCapture = false;
  releaseCapture();
  await inFlight;
  assert.equal(sb.sent.filter((msg) => msg.type === "frame").length, frameCount, "the pre-handoff capture is stale");
  assert.equal(sb.eval("Boolean(state.tabSessions.get(31).idleTimer)"), true);
  sb.debuggerEvent(VISIBLE, "Page.screencastFrame", {
    data: "stale-private", sessionId: 72, metadata: { timestamp: (Date.now() - 1000) / 1000 }
  });
  assert.equal(sb.sent.filter((msg) => msg.type === "frame").length, frameCount);
  sb.debuggerEvent(VISIBLE, "Page.screencastFrame", { data: "public", sessionId: 73 });
  assert.equal(sb.sent.filter((msg) => msg.type === "frame").at(-1).jpegBase64, "public");
});

test("in a handoff, Done and Cancel send handoff_decision for trusted clicks only, never the emergency stop", async (t) => {
  const { sb, pages } = withSandbox(t);
  await observe(sb, VISIBLE);
  const page = pages.page(VISIBLE);
  await waitFor(() => page.shown, "the indicator to show");
  const decisions = () => sb.sent.filter((msg) => msg.type === "handoff_decision");
  assert.equal(page.part("done").hasAttribute("hidden"), true, "no Done outside a handoff");
  page.part("done").dispatch("click");
  await sleep(30);
  assert.equal(decisions().length, 0);

  await sb.deliver({ type: "tab_control", state: "human_handoff", tabId: VISIBLE, title: "Sign in" });
  await waitFor(() => page.part("text").textContent === "· Sign in", "handoff pill");
  const done = page.part("done");
  done.dispatch("click", { isTrusted: false });
  done.dispatch("click", { detail: 0 });
  await sleep(30);
  assert.equal(decisions().length, 0, "a script or a keyboard press does not answer the handoff");

  done.dispatch("click");
  await waitFor(() => decisions().length === 1, "Done");
  assert.deepEqual(decisions()[0], { type: "handoff_decision", tabId: VISIBLE, decision: "continue" });
  page.part("stop").dispatch("click");
  await waitFor(() => decisions().length === 2, "Cancel");
  assert.deepEqual(decisions()[1], { type: "handoff_decision", tabId: VISIBLE, decision: "cancel" });
  assert.equal(stopRequests(sb).length, 0, "Cancel in a handoff is not the emergency stop");
});
