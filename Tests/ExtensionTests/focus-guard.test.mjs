import test from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox } = require("./support/background-sandbox.cjs");

const SETTLE_MS = 260;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// The user is in another app: no Chrome window has focus. Tab 11 is what they last looked at in window 1.
function userElsewhere(t, { focused = false } = {}) {
  const sb = createBackgroundSandbox({
    tabs: [
      { id: 11, windowId: 1, url: "https://mail.example.com/", active: true },
      { id: 12, windowId: 1, url: "https://web.whatsapp.com/", active: false },
      { id: 13, windowId: 1, url: "http://localhost:5174/", active: false }
    ],
    windows: [{ id: 1, focused }]
  });
  t.after(() => sb.dispose());
  return sb;
}

const activeTab = async (sb, windowId = 1) =>
  (await sb.eval(`chrome.tabs.query({ windowId: ${windowId} })`)).find((tab) => tab.active)?.id;

test("a page that switches the active tab while Chrome is in the background gets the user's tab back", async (t) => {
  const sb = userElsewhere(t);
  assert.equal(await sb.call("armFocusGuard", "req-1"), true);

  // Another extension (or a page) makes its tab the active one, Chrome still behind the user's app.
  sb.activateTab(12);
  await sleep(SETTLE_MS);

  assert.equal(await activeTab(sb), 11);
  assert.deepEqual(sb.callsTo("tabs.update").map((c) => [c.args[0], c.args[1]]), [[11, { active: true }]]);
});

test("the guard stays armed for a grace period after the request ends", async (t) => {
  const sb = userElsewhere(t);
  await sb.call("armFocusGuard", "req-1");
  sb.call("disarmFocusGuard", "req-1");

  // The share handoff answers after the click returned.
  sb.activateTab(12);
  await sleep(SETTLE_MS);
  assert.equal(await activeTab(sb), 11);

  sb.eval("focusGuard.graceUntil = 0");
  sb.activateTab(13);
  await sleep(SETTLE_MS);
  assert.equal(await activeTab(sb), 13, "after the grace period a tab change is left alone");
});

test("when Chrome comes to the front with the change, the tab waits for the daemon's focus_guard_restore", async (t) => {
  const sb = userElsewhere(t);
  await sb.call("armFocusGuard", "req-1");

  // chrome.tabs.update({ active: true }) then chrome.windows.update({ focused: true }).
  sb.activateTab(12);
  await sb.eval("chrome.windows.update(1, { focused: true })");
  await sleep(SETTLE_MS);
  assert.equal(await activeTab(sb), 12, "Chrome has focus: maybe the user picked the tab, so it stays for now");

  // The daemon saw no user input, put the user's app back in front and says so.
  await sb.eval("chrome.windows.update(1, { focused: false })");
  await sb.deliver({ type: "request", id: "restore-1", command: "focus_guard_restore" });
  await sleep(30);
  assert.equal(await activeTab(sb), 11);
  assert.equal(sb.sent.filter((f) => f.id === "restore-1").length, 0, "focus_guard_restore has no response");
});

test("without focus_guard_restore, a tab picked while Chrome has focus stays", async (t) => {
  const sb = userElsewhere(t);
  await sb.call("armFocusGuard", "req-1");
  await sb.eval("chrome.windows.update(1, { focused: true })");
  sb.activateTab(13);
  await sleep(SETTLE_MS);
  assert.equal(await activeTab(sb), 13);
  assert.equal(sb.callsTo("tabs.update").length, 0);
});

test("the guard does not arm while the user is in Chrome", async (t) => {
  const sb = userElsewhere(t, { focused: true });
  assert.equal(await sb.call("armFocusGuard", "req-1"), false);
  await sb.eval("chrome.windows.update(1, { focused: false })");
  sb.activateTab(12);
  await sleep(SETTLE_MS);
  assert.equal(await activeTab(sb), 12);
});

test("a tab UseMac activates on purpose is not put back", async (t) => {
  const sb = userElsewhere(t);
  const { response } = await sb.request({ type: "request", id: "open-activate", command: "open", url: "", tabId: 13, activate: true });
  assert.equal(response.ok, true, JSON.stringify(response.error));
  await sleep(SETTLE_MS);
  assert.equal(await activeTab(sb), 13);

  // A later change by the page in the same window goes back to UseMac's tab, not the older one.
  await sb.call("armFocusGuard", "req-2");
  sb.activateTab(12);
  await sleep(SETTLE_MS);
  assert.equal(await activeTab(sb), 13);
});

test("a tab the user closed meanwhile is not resurrected", async (t) => {
  const sb = userElsewhere(t);
  await sb.call("armFocusGuard", "req-1");
  sb.activateTab(12);
  await sb.eval("chrome.tabs.remove(11)");
  await sleep(SETTLE_MS);
  assert.equal(await activeTab(sb), 12);
  assert.equal(sb.callsTo("tabs.update").length, 0);
});
