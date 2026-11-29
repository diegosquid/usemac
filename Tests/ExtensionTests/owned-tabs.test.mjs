import test from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox } = require("./support/background-sandbox.cjs");

// Restricted pages open without attaching the debugger, which keeps these tests about tab ownership only.
const PAGE = "https://chromewebstore.google.com/detail/usemac/abcdefghijklmnop";

let counter = 0;
const nextId = () => `owned-${++counter}`;

function withSandbox(t, options) {
  const sandbox = createBackgroundSandbox(options);
  t.after(() => sandbox.dispose());
  return sandbox;
}

async function openTab(sb, extra = {}) {
  const { response } = await sb.request({ type: "request", id: nextId(), command: "open", url: PAGE, stream: false, ...extra });
  assert.equal(response.ok, true, JSON.stringify(response.error));
  return response.tabId;
}

test("close_owned_tabs closes only tabs UseMac opened, and keeps the ones asked for", async (t) => {
  const sb = withSandbox(t, {
    tabs: [{ id: 501, windowId: 1, url: "https://mail.example.com/", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  const first = await openTab(sb);
  const second = await openTab(sb);
  // A user tab reached through tabId is used, but it is not UseMac's to close.
  await sb.request({ type: "request", id: nextId(), command: "open", url: "", tabId: 501, activate: true });

  const { response } = await sb.request({ type: "request", id: nextId(), command: "close_owned_tabs", keepTabIds: [first] });
  assert.equal(response.ok, true);
  assert.deepEqual(response.closedTabs.map((c) => c.tabId), [second]);
  assert.deepEqual(response.keptTabs.map((k) => [k.tabId, k.reason]), [[first, "asked to keep"]]);
  assert.deepEqual(sb.callsTo("tabs.remove").map((c) => c.args[0]), [second]);

  // The kept tab is still owned: a later cleanup closes it, and never touches the user's tab.
  const again = await sb.request({ type: "request", id: nextId(), command: "close_owned_tabs", keepTabIds: [] });
  assert.deepEqual(again.response.closedTabs.map((c) => c.tabId), [first]);
  assert.ok(!sb.callsTo("tabs.remove").some((c) => c.args[0] === 501));
});

test("close_owned_tabs with closeTabIds closes only the finished task's tabs", async (t) => {
  const sb = withSandbox(t, {
    tabs: [{ id: 551, windowId: 1, url: "https://mail.example.com/", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  const mine = await openTab(sb);
  const kept = await openTab(sb);
  // Another agent's task opened this one after the daemon built its keep list.
  const theirs = await openTab(sb);

  const { response } = await sb.request({
    type: "request", id: nextId(), command: "close_owned_tabs", keepTabIds: [kept], closeTabIds: [mine, kept]
  });
  assert.equal(response.ok, true);
  assert.deepEqual(response.closedTabs.map((c) => c.tabId), [mine]);
  assert.deepEqual(response.keptTabs.map((k) => [k.tabId, k.reason]), [[kept, "asked to keep"]]);
  assert.deepEqual(sb.callsTo("tabs.remove").map((c) => c.args[0]), [mine], "the other task's tab stays open");

  // It is still owned: a later cleanup without closeTabIds (no task) closes it as before.
  const again = await sb.request({ type: "request", id: nextId(), command: "close_owned_tabs", keepTabIds: [] });
  assert.deepEqual(again.response.closedTabs.map((c) => c.tabId).sort(), [kept, theirs].sort());
});

test("close_owned_tabs keeps the UseMac tab the user is looking at", async (t) => {
  const sb = withSandbox(t, {
    tabs: [{ id: 601, windowId: 1, url: "https://example.com/", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  const visible = await openTab(sb, { activate: true });
  const { response } = await sb.request({ type: "request", id: nextId(), command: "close_owned_tabs" });
  assert.deepEqual(response.closedTabs, []);
  assert.deepEqual(response.keptTabs.map((k) => [k.tabId, k.reason]), [[visible, "the user is looking at it"]]);
  assert.equal(sb.callsTo("tabs.remove").length, 0);
});

test("a tab closed by the user is forgotten", async (t) => {
  const sb = withSandbox(t, {
    tabs: [{ id: 701, windowId: 1, url: "https://example.com/", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  const owned = await openTab(sb);
  await sb.chrome.tabs.remove(owned);
  const { response } = await sb.request({ type: "request", id: nextId(), command: "close_owned_tabs" });
  assert.deepEqual(response.closedTabs, []);
  assert.deepEqual(response.keptTabs, []);
});

test("finishing tasks in their own windows does not accumulate closed saved UseMac groups", async (t) => {
  const sb = withSandbox(t, {
    tabs: [{ id: 751, windowId: 1, url: "https://example.com/", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  for (let cycle = 0; cycle < 3; cycle++) {
    const owned = await openTab(sb, { newWindow: true });
    const { response } = await sb.request({ type: "request", id: nextId(), command: "close_owned_tabs", closeTabIds: [owned] });
    assert.deepEqual(response.closedTabs.map((tab) => tab.tabId), [owned]);
    assert.equal(sb.savedGroups.size, 0, "no closed saved group left on the bookmarks bar");
    assert.equal(sb.tabs.has(751), true, "the user's original tab stays open");
  }
});

test("cleanup does not ungroup an owned tab moved into the user's group", async (t) => {
  const sb = withSandbox(t, {
    tabs: [
      { id: 761, windowId: 1, url: "https://example.com/", groupId: 81 },
      { id: 762, windowId: 1, url: "https://example.com/user", groupId: 81, active: true }
    ],
    groups: [{ id: 81, windowId: 1, title: "Work", color: "red" }],
    session: { usemacOwnedTabIds: [761] }
  });
  await sb.request({ type: "request", id: nextId(), command: "close_owned_tabs" });
  assert.equal(sb.callsTo("tabs.ungroup").length, 0);
  assert.equal(sb.tabs.get(762).groupId, 81);
});

test("a failed ungroup keeps the tab for retry instead of saving another closed group", async (t) => {
  const sb = withSandbox(t, { tabs: [{ id: 771, windowId: 1, url: "https://example.com/", active: true }] });
  const owned = await openTab(sb, { newWindow: true });
  sb.chrome.tabs.ungroup = async () => { throw new Error("Tabs cannot be edited right now"); };
  const { response } = await sb.request({ type: "request", id: nextId(), command: "close_owned_tabs" });
  assert.deepEqual(response.closedTabs, []);
  assert.equal(response.keptTabs[0].tabId, owned);
  assert.equal(sb.callsTo("tabs.remove").length, 0);
});

test("a download starting during ungroup keeps the tab open", async (t) => {
  const sb = withSandbox(t, { tabs: [{ id: 781, windowId: 1, url: "https://example.com/", active: true }] });
  const owned = await openTab(sb, { newWindow: true });
  const ungroup = sb.chrome.tabs.ungroup;
  sb.chrome.tabs.ungroup = async (ids) => {
    await ungroup(ids);
    sb.downloads.create({ id: 1, url: PAGE + "/download", state: "in_progress" });
  };
  const { response } = await sb.request({ type: "request", id: nextId(), command: "close_owned_tabs" });
  assert.deepEqual(response.closedTabs, []);
  assert.deepEqual(response.keptTabs.map(({ tabId, reason }) => [tabId, reason]), [[owned, "a download is still running"]]);
  assert.equal(sb.callsTo("tabs.remove").length, 0);
});

test("close_owned_tabs preserves the tab when its window becomes focused during ungroup", async (t) => {
  const sb = withSandbox(t, {
    tabs: [{ id: 791, windowId: 1, url: "https://example.com/", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  const owned = await openTab(sb, { newWindow: true });
  const ownedWindowId = sb.tabs.get(owned).windowId;
  const ungroup = sb.chrome.tabs.ungroup;
  sb.chrome.tabs.ungroup = async (ids) => {
    await ungroup(ids);
    sb.windows.get(1).focused = false;
    sb.windows.get(ownedWindowId).focused = true;
  };

  const { response } = await closeOwned(sb);
  assert.equal(sb.callsTo("tabs.ungroup").length, 1);
  assert.deepEqual(response.closedTabs, []);
  assert.deepEqual(response.keptTabs.map(({ tabId, reason }) => [tabId, reason]), [
    [owned, "the user is looking at it"]
  ]);
  assert.equal(sb.callsTo("tabs.remove").length, 0);
});

test("close_owned_tabs keeps the tab if the final focus lookup fails", async (t) => {
  const sb = withSandbox(t, { tabs: [{ id: 792, url: "https://example.com/", active: true }] });
  const owned = await openTab(sb, { newWindow: true });
  const getLastFocused = sb.chrome.windows.getLastFocused;
  sb.chrome.windows.getLastFocused = async (query) => {
    assert.deepEqual(Array.from(query.windowTypes), ["normal"]);
    if (sb.callsTo("tabs.ungroup").length) throw new Error("Window focus unavailable");
    return getLastFocused(query);
  };

  const { response } = await closeOwned(sb);
  assert.deepEqual(response.closedTabs, []);
  assert.deepEqual(response.keptTabs.map(({ tabId, reason }) => [tabId, reason]), [
    [owned, "window focus unavailable"]
  ]);
  assert.equal(sb.callsTo("tabs.remove").length, 0);
});

test("browser_open reports a created tab when newTab is false and there are no normal windows", async (t) => {
  for (const url of [PAGE, "https://example.com/new"]) {
    const sb = withSandbox(t, { windows: [] });
    const { response } = await sb.request({
      type: "request", id: nextId(), command: "open", newTab: false, stream: false, url
    });
    assert.equal(response.ok, true, JSON.stringify(response.error));
    assert.equal(Boolean(response.restricted), url === PAGE);
    assert.equal(response.createdTab, true);
    assert.deepEqual(sb.session.usemacOwnedTabIds, [response.tabId]);
    assert.equal(sb.callsTo("windows.create").length, 1);
  }
});

test("hello identifies the same extension instance after reload and a different instance in another profile", async (t) => {
  const stored = {};
  let writes = 0;
  function worker(localStore) {
    const sb = withSandbox(t);
    sb.chrome.storage.local.get = async (keys) =>
      Object.fromEntries(Array.from(keys).filter((key) => key in localStore).map((key) => [key, localStore[key]]));
    sb.chrome.storage.local.set = async (items) => {
      writes++;
      Object.assign(localStore, items);
    };
    sb.markReady();
    return sb;
  }

  const first = worker(stored);
  await Promise.all([first.call("sendHello"), first.call("sendHello")]);
  const hello = first.sent.find(({ type }) => type === "hello");
  assert.match(hello.extensionInstanceId, /^[0-9a-f]{32}$/);
  assert.equal(hello.extensionInstanceId, stored.usemacExtensionInstanceId);
  assert.equal(writes, 1, "concurrent hellos share the same storage write");
  first.dispose();

  const reloaded = worker(stored);
  await reloaded.call("sendHello");
  assert.equal(reloaded.sent.find(({ type }) => type === "hello").extensionInstanceId, hello.extensionInstanceId);
  assert.equal(writes, 1, "reloading does not overwrite the stored identity");

  const other = worker({});
  await other.call("sendHello");
  assert.notEqual(other.sent.find(({ type }) => type === "hello").extensionInstanceId, hello.extensionInstanceId);
  assert.equal(writes, 2);
});

test("the tab list marks UseMac's own tabs, never the user's", async (t) => {
  const sb = withSandbox(t, {
    tabs: [{ id: 801, windowId: 1, url: "https://forum.example.com/weekend", active: true }],
    windows: [{ id: 1, focused: true }]
  });
  const owned = await openTab(sb);
  const { response } = await sb.request({ type: "request", id: nextId(), command: "tabs" });
  const byId = Object.fromEntries(response.tabs.map((tab) => [tab.tabId, tab]));
  assert.equal(byId[owned].usemac, true);
  assert.equal(byId[801].usemac, undefined);
});

test("authenticated ready restores live owned tabs after reload without blocking profile_info", async (t) => {
  const sb = withSandbox(t, {
    tabs: [
      { id: 811, url: PAGE },
      { id: 812, url: "https://example.com/", active: true }
    ]
  });
  assert.equal(sb.session.usemacOwnedTabIds, undefined, "reload lost the session storage");
  let releaseValidation;
  const validation = new Promise((resolve) => { releaseValidation = resolve; });
  const originalGet = sb.chrome.tabs.get;
  sb.chrome.tabs.get = async (id) => {
    if (id === 811) await validation;
    return originalGet(id);
  };

  sb.markReady();
  sb.eval(`
    state.authState = "authenticating";
    state.awaitingAuthResult = true;
    state.ws.onmessage({ data: '{"type":"ready","ownedTabIds":[811,819]}' });
  `);
  await new Promise(setImmediate);
  assert.ok(sb.sent.some(({ type }) => type === "profile_info"), "profile info does not wait for tab validation");
  assert.equal(sb.session.usemacOwnedTabIds, undefined);
  releaseValidation();

  const { response } = await closeOwned(sb);
  assert.deepEqual(response.closedTabs.map(({ tabId }) => tabId), [811]);
  assert.deepEqual(sb.callsTo("tabs.remove").map(({ args }) => args[0]), [811]);
  assert.ok(sb.tabs.has(812));
});

test("sync_owned_tabs merges concurrent restores and opens, ignoring closed and invalid IDs", async (t) => {
  const sb = withSandbox(t, {
    tabs: [
      { id: 821, url: "https://example.com/", active: true },
      { id: 822, url: PAGE },
      { id: 823, url: PAGE }
    ],
    apiDelayMs: (api) => api === "tabs.get" ? 10 : 0
  });
  sb.markReady();
  await Promise.all([
    sb.deliver({ type: "sync_owned_tabs", tabIds: [822, 829, "821", -1, 0, null, 2.5, 822] }),
    sb.deliver({ type: "sync_owned_tabs", tabIds: [823] })
  ]);
  const created = await openTab(sb);
  assert.deepEqual(sb.session.usemacOwnedTabIds, [822, 823, created]);
  const { response } = await closeOwned(sb);
  assert.deepEqual(response.closedTabs.map(({ tabId }) => tabId), [822, 823, created]);
  assert.ok(sb.tabs.has(821), "a string ID could not mark the user's tab as owned");
});

const DOWNLOAD_TAB = 851;
const DOWNLOAD_PAGE = "https://app.example.com/reports";

function withOwnedDownloadTab(t, url = DOWNLOAD_PAGE, options = {}) {
  return withSandbox(t, {
    tabs: [{ id: DOWNLOAD_TAB, windowId: 1, url }],
    session: { usemacOwnedTabIds: [DOWNLOAD_TAB] },
    ...options
  });
}

function closeOwned(sb) {
  return sb.request({ type: "request", id: nextId(), command: "close_owned_tabs" });
}

async function assertDownloadKeepsTab(sb) {
  const { response } = await closeOwned(sb);
  assert.equal(response.ok, true);
  assert.deepEqual(response.closedTabs, []);
  assert.deepEqual(response.keptTabs.map(({ tabId, reason }) => [tabId, reason]), [
    [DOWNLOAD_TAB, "a download is still running"]
  ]);
  assert.equal(sb.callsTo("tabs.remove").length, 0);
}

test("close_owned_tabs keeps a tab with a download redirected from its origin to a CDN", async (t) => {
  const sb = withOwnedDownloadTab(t);
  sb.downloads.create({
    id: 1,
    url: "https://app.example.com/download",
    finalUrl: "https://cdn.example.net/report?signature=abc",
    state: "in_progress"
  });
  await assertDownloadKeepsTab(sb);
  assert.deepEqual(sb.callsTo("downloads.search").map(({ args: [query] }) => query), [{ state: "in_progress" }]);
});

test("close_owned_tabs finds an active Blob download after a service-worker restart", async (t) => {
  const downloadStore = new Map();
  const first = withOwnedDownloadTab(t, DOWNLOAD_PAGE, { downloadStore });
  first.downloads.create({ id: 1, url: "blob:https://app.example.com/report", state: "in_progress" });
  first.dispose();

  const cold = withOwnedDownloadTab(t, DOWNLOAD_PAGE, { downloadStore, session: first.session });
  assert.equal(cold.eval("state.downloads.size"), 0);
  await assertDownloadKeepsTab(cold);
  assert.deepEqual(cold.callsTo("downloads.search").map(({ args: [query] }) => query), [{ state: "in_progress" }]);
});

test("close_owned_tabs rechecks downloads created while tabs.get is pending", async (t) => {
  let downloadCreated = false;
  let sb;
  sb = withOwnedDownloadTab(t, DOWNLOAD_PAGE, {
    apiDelayMs: (api) => {
      if (api !== "tabs.get" || downloadCreated) return 0;
      downloadCreated = true;
      assert.equal(sb.callsTo("downloads.search").length, 1);
      sb.downloads.create({ id: 1, url: "https://app.example.com/download", state: "in_progress" });
      return 10;
    }
  });
  await assertDownloadKeepsTab(sb);
  assert.equal(downloadCreated, true);
});

test("close_owned_tabs does not match a download and a tab solely on opaque origins", async (t) => {
  const sb = withOwnedDownloadTab(t, "data:text/html,local");
  sb.downloads.create({
    id: 1, url: "blob:null/other-document", referrer: "data:text/html,other", state: "in_progress"
  });
  const { response } = await closeOwned(sb);
  assert.equal(response.ok, true);
  assert.deepEqual(response.closedTabs.map(({ tabId }) => tabId), [DOWNLOAD_TAB]);
  assert.deepEqual(response.keptTabs, []);
});

test("close_owned_tabs keeps candidate tabs when the download status query fails", async (t) => {
  const sb = withOwnedDownloadTab(t, DOWNLOAD_PAGE, {
    downloadSearch: () => { throw new Error("downloads service unavailable"); }
  });
  const { response } = await closeOwned(sb);
  assert.equal(response.ok, true);
  assert.deepEqual(response.closedTabs, []);
  assert.deepEqual(response.keptTabs.map(({ tabId, reason }) => [tabId, reason]), [
    [DOWNLOAD_TAB, "download status unavailable"]
  ]);
  assert.equal(sb.callsTo("tabs.remove").length, 0);
});

test("close_owned_tabs uses the Page download association even without a matching origin", async (t) => {
  const sb = withOwnedDownloadTab(t);
  const url = "https://cdn.example.net/report";
  sb.debuggerEvent(DOWNLOAD_TAB, "Page.downloadWillBegin", { url, suggestedFilename: "report.csv" });
  sb.downloads.create({ id: 1, url, state: "in_progress" });
  await assertDownloadKeepsTab(sb);
});

test("sequential opens reuse a verified owned work tab and leave stale or foreign tabs alone", async (t) => {
  const sb = withSandbox(t, { tabs: [{ id: 801, active: true, windowId: 1, url: PAGE }] });
  const newURL = PAGE + "?next=1";
  const first = await openTab(sb);
  assert.equal(await openTab(sb, { workTab: { tabId: first, url: PAGE }, url: newURL }), first);
  assert.equal(sb.tabs.get(first).url, newURL);
  assert.notEqual(await openTab(sb, { workTab: { tabId: first, url: PAGE } }), first, "the URL changed");
  assert.notEqual(await openTab(sb, { workTab: { tabId: 801, url: PAGE } }), 801, "a personal tab is never reused");
  await sb.chrome.tabs.remove(first);
  assert.notEqual(await openTab(sb, { workTab: { tabId: first, url: newURL } }), first, "a closed work tab is replaced");
  assert.equal(sb.tabs.get(801).url, PAGE, "the user's existing tab is untouched");
});

test("reuse skips pinned, foreground, and downloading tabs", async (t) => {
  const sb = withSandbox(t, { tabs: [{ id: 811, active: true, windowId: 1, url: PAGE }] });
  const pinned = await openTab(sb);
  sb.tabs.get(pinned).pinned = true;
  const visible = await openTab(sb, { workTab: { tabId: pinned, url: PAGE }, activate: true });
  assert.notEqual(visible, pinned);
  const downloading = await openTab(sb, { workTab: { tabId: visible, url: PAGE } });
  assert.notEqual(downloading, visible);
  sb.downloads.create({ id: 23, url: PAGE + "/file", state: "in_progress" });
  const next = await openTab(sb, { workTab: { tabId: downloading, url: PAGE } });
  assert.notEqual(next, downloading);
  assert.equal(sb.tabs.get(pinned).url, PAGE);
  assert.equal(sb.tabs.get(visible).url, PAGE);
  assert.equal(sb.tabs.get(downloading).url, PAGE);
});

test("scoped cleanup delivers requested tabs and preserves tabs the user has taken over", async (t) => {
  const sb = withSandbox(t);
  const delivered = await openTab(sb);
  const pinned = await openTab(sb);
  sb.tabs.get(pinned).pinned = true;
  const temporary = await openTab(sb);
  const result = await sb.request({
    type: "request", id: nextId(), command: "close_owned_tabs",
    closeTabIds: [delivered, pinned, temporary], releaseTabIds: [delivered]
  });
  assert.deepEqual(result.response.closedTabs.map(({ tabId }) => tabId), [temporary]);
  assert.deepEqual(result.response.keptTabs.map(({ tabId }) => tabId), [delivered, pinned]);
  sb.tabs.get(pinned).pinned = false;
  const next = await sb.request({ type: "request", id: nextId(), command: "close_owned_tabs" });
  assert.deepEqual(next.response.closedTabs, []);
});
