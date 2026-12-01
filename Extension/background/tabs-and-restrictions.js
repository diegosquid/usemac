// UseMac tab groups, tab resolution, and restricted page handling.

const USEMAC_GROUP_TITLE = "UseMac";
const USEMAC_GROUP_COLOR = "blue";

let usemacGroupChain = Promise.resolve();

function withUsemacGroupLock(fn) {
  const next = usemacGroupChain.then(fn, fn);
  usemacGroupChain = next.catch(() => {});
  return next;
}

// Chrome group IDs and this registry share a browser-session lifetime. Titles are for display:
// two tasks (or a personal group) can have the same title.
const TASK_GROUPS_KEY = "usemacTaskGroups";

async function taskGroups() {
  return (await chrome.storage.session.get(TASK_GROUPS_KEY))[TASK_GROUPS_KEY] || {};
}

async function storeTaskGroups(groups) {
  await chrome.storage.session.set({ [TASK_GROUPS_KEY]: groups });
}

function sameGroup(group, record) {
  return record && group.title === record.title && group.windowId === record.windowId;
}

async function legacyGroupIds() {
  const key = "usemacGroupIdsByWindow";
  const remembered = (await chrome.storage.session.get(key))[key] || {};
  const groups = await chrome.tabGroups.query({ title: USEMAC_GROUP_TITLE });
  return new Set(groups.filter(group => remembered[group.windowId] === group.id).map(group => group.id));
}

async function groupNewWorkTab(tab, task, url) {
  if (tab.pinned || !chrome.tabs.group || !chrome.tabGroups?.query) return;
  try {
    await withUsemacGroupLock(async () => {
      const groups = await taskGroups();
      const live = await chrome.tabGroups.query({ windowId: tab.windowId });
      const existing = task?.taskId && live.find(group => sameGroup(group, groups[group.id])
        && groups[group.id].taskId === task.taskId);
      const id = await chrome.tabs.group(existing ? { groupId: existing.id, tabIds: [tab.id] }
        : { createProperties: { windowId: tab.windowId }, tabIds: [tab.id] });
      try {
        if (!existing) {
          const title = task?.title || new URL(url).hostname || tab.title || "New tab";
          await chrome.tabGroups.update(id, { title, color: USEMAC_GROUP_COLOR, collapsed: false });
          groups[id] = { taskId: task?.taskId ?? null, title, windowId: tab.windowId, members: [] };
        }
        groups[id].members.push(tab.id);
        await storeTaskGroups(groups);
      } catch (error) {
        await chrome.tabs.ungroup([tab.id]);
        throw error;
      }
    });
  } catch (_) { /* Tab grouping is optional in popup windows and while the user is dragging a tab. */ }
}

chrome.tabGroups?.onRemoved?.addListener(group => {
  withUsemacGroupLock(async () => {
    const groups = await taskGroups();
    if (!groups[group.id]) return;
    delete groups[group.id];
    await storeTaskGroups(groups);
  }).catch(() => {});
});

// Dissolve only the groups whose work tabs are all finished. Chrome deletes an empty group
// after ungroup(), including its saved copy. Delivered and user-added tabs stay open.
async function dissolveFinishedGroups(finishedIds) {
  return withUsemacGroupLock(async () => {
    const groups = await taskGroups();
    const personalTabs = new Set();
    const deferredTabs = new Set();
    if (!Object.values(groups).some(record => record.members.some(id => finishedIds.has(id)))) {
      return { personalTabs, deferredTabs };
    }
    const live = new Map((await chrome.tabGroups.query({})).map(group => [group.id, group]));
    for (const [key, record] of Object.entries(groups)) {
      const group = live.get(Number(key));
      if (!group || !sameGroup(group, record)) {
        delete groups[key];
        continue;
      }
      if (!record.members.some(id => finishedIds.has(id))) continue;
      const tabs = await chrome.tabs.query({ groupId: group.id });
      if (tabs.some(tab => record.members.includes(tab.id) && !finishedIds.has(tab.id))) continue;
      try {
        if (tabs.length) await chrome.tabs.ungroup(tabs.map(tab => tab.id));
      } catch (_) {
        for (const id of record.members) deferredTabs.add(id);
        continue;
      }
      for (const tab of tabs) {
        if (!record.members.includes(tab.id)) personalTabs.add(tab.id);
      }
      delete groups[key];
    }
    await storeTaskGroups(groups);
    return { personalTabs, deferredTabs };
  });
}

async function resolveTargetTab(requestedTabId) {
  if (requestedTabId != null) {
    const tab = await chrome.tabs.get(requestedTabId);
    return tab;
  }
  if (state.lastTabId != null) {
    try {
      return await chrome.tabs.get(state.lastTabId);
    } catch (_) {
      state.lastTabId = null;
    }
  }
  const owned = await loadOwnedTabIds();
  const workTabs = (await chrome.tabs.query({})).filter(tab => owned.has(tab.id));
  if (workTabs.length) return workTabs.find(tab => tab.active) || workTabs[workTabs.length - 1];
  // Older extensions also grouped explicitly selected tabs in the legacy UseMac group.
  if (chrome.tabGroups?.query) {
    try {
      const groups = await legacyGroupIds();
      if (groups.size) {
        for (const groupId of groups) {
          const groupTabs = await chrome.tabs.query({ groupId });
          const candidate = groupTabs?.find((t) => t.active) || groupTabs?.[groupTabs.length - 1];
          if (candidate) {
            return candidate;
          }
        }
      }
    } catch (_) {}
  }
  throw {
    code: "NO_USEMAC_TAB",
    message: "No UseMac tab is open. Call browser_open first, or pass a tabId from browser_tabs."
  };
}

function assertAllowedUrl(url) {
  if (typeof url !== "string") {
    throw URL_BLOCKED_ERROR;
  }
  if (url === "about:blank") {
    return url;
  }
  let parsed;
  try {
    parsed = new URL(url);
  } catch (_) {
    throw URL_BLOCKED_ERROR;
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    throw URL_BLOCKED_ERROR;
  }
  return url;
}

// --- Restricted pages -------------------------------------------------------------------------------------------
// Chrome refuses chrome.debugger.attach (and therefore every CDP command UseMac uses) on browser-internal pages,
// extension stores and, without "Allow access to file URLs", file:// pages. chrome.tabs.* and chrome.windows.* still
// work there, so navigation and tab activation keep working; observe/extract/screenshot/act answer RESTRICTED_PAGE.

// Schemes the debugger may attach to. Every other scheme (chrome:, chrome-extension:, devtools:, view-source:,
// edge:, brave:, ...) is browser-internal. about: is special-cased below.
const SCRIPTABLE_SCHEMES = new Set(["http:", "https:", "data:", "blob:", "filesystem:", "chrome-error:"]);

// Extension stores. `browsers: null` means every Chromium browser refuses it. Chrome treats the whole
// chrome.google.com host as the legacy Web Store origin, including /webstore/devconsole.
const EXTENSION_STORE_HOSTS = [
  { host: "chrome.google.com", browsers: null },
  { host: "chromewebstore.google.com", browsers: null },
  { host: "microsoftedge.microsoft.com", browsers: ["edge"] },
  { host: "addons.opera.com", browsers: ["opera"] }
];

const RESTRICTED_REASON_TEXT = {
  extension_store: "extension store page",
  browser_page: "browser-internal page",
  file_access: "file:// page without file URL access",
  policy: "blocked for extensions by browser policy",
  refused: "Chrome refused to let the extension script it"
};

// Error strings Chrome returns from chrome.debugger.attach / sendCommand on pages extensions may not script.
const RESTRICTED_ERROR_PATTERNS = [
  /cannot be scripted/i,
  /Cannot access a [a-z][a-z0-9+.-]*:(\/\/)? ?URL/i,
  /Cannot attach to this target/i,
  /Cannot access contents of (the page|url)/i
];

// Errors that only mean "the debugger went away"; they point at a restricted page when the tab is now on one.
const DETACHED_ERROR_PATTERNS = [/Debugger is not attached/i, /Detached while handling command/i, /target closed/i];

// The browser family, from what a worker can see: the user agent, navigator.brave and navigator.userAgentData.brands.
// Arc, Chromium and Chrome's Beta, Dev and Canary builds all look like "chrome" from here; the app tells them apart.
// Reported to the app in hello (`browser`).
function detectBrowserFlavor(nav = typeof navigator !== "undefined" ? navigator : null) {
  const ua = String(nav?.userAgent || "");
  if (/\bEdg(e|A|iOS)?\//.test(ua)) return "edge";
  if (/\bOPR\//.test(ua)) return "opera";
  if (nav?.brave && typeof nav.brave.isBrave === "function") return "brave";
  let brands = [];
  try {
    const list = nav?.userAgentData?.brands;
    brands = Array.isArray(list) ? list.map((entry) => String(entry?.brand || "")) : [];
  } catch (_) {}
  if (brands.includes("Microsoft Edge")) return "edge";
  if (brands.includes("Opera") || brands.includes("Opera GX")) return "opera";
  if (brands.includes("Brave")) return "brave";
  return "chrome";
}

const BROWSER_FLAVOR = detectBrowserFlavor();
const BROWSER_APP_NAMES = { chrome: "Google Chrome", edge: "Microsoft Edge", brave: "Brave Browser", opera: "Opera" };
const BROWSER_BUNDLE_IDS = {
  chrome: "com.google.Chrome",
  edge: "com.microsoft.edgemac",
  brave: "com.brave.Browser",
  opera: "com.operasoftware.Opera"
};
const BROWSER_EXTENSIONS_PAGES = {
  chrome: "chrome://extensions",
  edge: "edge://extensions",
  brave: "brave://extensions",
  opera: "opera://extensions"
};
// The name of a profile the user has not named. It follows the browser, so unnamed profiles in Chrome and Brave
// don't share a name; Google Chrome keeps "Chrome" (as do Arc and Chrome's other builds, which look like Chrome here).
const DEFAULT_PROFILE_NAMES = { chrome: "Chrome", edge: "Edge", brave: "Brave", opera: "Opera" };

function defaultProfileName() {
  return DEFAULT_PROFILE_NAMES[BROWSER_FLAVOR] || "Chrome";
}

// The browser as the app names it in `ready`, or null when the app sent none (older UseMac) or something unusable.
// The app also knows Chrome's channels and Arc apart, so its name wins in the native-fallback hints below.
function browserFromApp(msg) {
  const name = typeof msg?.browserName === "string" ? msg.browserName.trim() : "";
  const bundleId = typeof msg?.browserBundleId === "string" ? msg.browserBundleId.trim() : "";
  if (!name || name.length > 64 || /[\u0000-\u001f"\\]/.test(name)) return null;
  if (!/^[A-Za-z0-9.-]{1,128}$/.test(bundleId)) return null;
  return { name, bundleId };
}

// The app name native observe/act take for this browser, and its bundle ID.
function browserAppName() {
  return state.appBrowser?.name || BROWSER_APP_NAMES[BROWSER_FLAVOR] || "Google Chrome";
}

function browserBundleId() {
  return state.appBrowser?.bundleId || BROWSER_BUNDLE_IDS[BROWSER_FLAVOR] || "com.google.Chrome";
}

function hostMatchesDomain(host, domain) {
  return host === domain || host.endsWith(`.${domain}`);
}

// Returns null when the debugger can script `url`, otherwise a reason key from RESTRICTED_REASON_TEXT.
// options.fileAccess: whether the user allowed file URL access; options.browser: "chrome" | "edge" | "opera" | "brave".
function restrictedPageReason(url, options = {}) {
  if (typeof url !== "string" || url.trim() === "") {
    return null;
  }
  let parsed;
  try {
    parsed = new URL(url.trim());
  } catch (_) {
    return null;
  }
  const protocol = parsed.protocol.toLowerCase();
  if (protocol === "http:" || protocol === "https:") {
    const host = parsed.hostname.toLowerCase().replace(/\.$/, "");
    const browser = options.browser || BROWSER_FLAVOR;
    for (const store of EXTENSION_STORE_HOSTS) {
      if (store.browsers && !store.browsers.includes(browser)) continue;
      if (hostMatchesDomain(host, store.host)) return "extension_store";
    }
    return null;
  }
  if (protocol === "about:") {
    const page = parsed.pathname.toLowerCase();
    return page === "blank" || page === "srcdoc" ? null : "browser_page";
  }
  if (protocol === "file:") {
    return options.fileAccess === true ? null : "file_access";
  }
  return SCRIPTABLE_SCHEMES.has(protocol) ? null : "browser_page";
}

function isRestrictedChromeError(errOrMessage) {
  const msg = typeof errOrMessage === "string" ? errOrMessage : errOrMessage?.message;
  return typeof msg === "string" && RESTRICTED_ERROR_PATTERNS.some((re) => re.test(msg));
}

async function fileSchemeAccessAllowed() {
  try {
    if (typeof chrome.extension?.isAllowedFileSchemeAccess === "function") {
      return (await chrome.extension.isAllowedFileSchemeAccess()) === true;
    }
  } catch (_) {}
  return false;
}

// A tab that is navigating reports its destination in pendingUrl; that is the page any command would hit.
function effectiveTabUrl(tab) {
  return tab?.pendingUrl || tab?.url || "";
}

async function tabRestrictionReason(tab) {
  const url = effectiveTabUrl(tab);
  if (!url) return null;
  const fileAccess = /^file:/i.test(url) ? await fileSchemeAccessAllowed() : false;
  return restrictedPageReason(url, { fileAccess });
}

async function getTabOrNull(tabId) {
  if (tabId == null) return null;
  try {
    return (await chrome.tabs.get(tabId)) || null;
  } catch (_) {
    return null;
  }
}

function restrictedPageGuidance(tab, { activated = false } = {}) {
  const tabId = tab?.id ?? null;
  const url = effectiveTabUrl(tab);
  const tabRef = tabId != null ? String(tabId) : "<tabId>";
  const appName = browserAppName();
  let text;
  if (activated) {
    text = `The tab is now the active tab of its window. Use native observe/act with app "${appName}" to work on it.`;
  } else if (tab?.active) {
    text = `use native observe/act with app "${appName}": it is already the active tab of its window, and native observe only sees the active tab of each window.`;
  } else {
    text = `make it the active tab of its window with browser_open {"tabId":${tabRef},"url":"","activate":true}`;
    if (/^https?:/i.test(url)) {
      text += ` (or open it in a separate UseMac window with browser_open ${JSON.stringify({ url, newWindow: true })})`;
    }
    text += `, then use native observe/act with app "${appName}" (native observe only sees the active tab of each window).`;
  }
  text += ` The native route requires the ${appName} window to be visible on screen. In the background, the browser may omit the AXWebArea or fields may ignore setValue.`;
  text += ` If observe shows only the browser toolbar or setValue returns effect: "none", use "foreground": true to briefly focus the window, act, and restore the previous focus.`;
  text += ` To leave the page, call browser_open with this tabId and another URL.`;
  return text;
}

function restrictedPageError(tab, reason, chromeMessage = null) {
  const tabId = tab?.id ?? null;
  const url = effectiveTabUrl(tab);
  const what = RESTRICTED_REASON_TEXT[reason] || RESTRICTED_REASON_TEXT.refused;
  let message = `Chrome does not allow extensions to script this page (${what}${url ? `: ${url}` : ""})`;
  message += tabId != null ? `, so tab ${tabId} cannot be observed or operated through the extension.` : ".";
  message += ` To work on it, ${restrictedPageGuidance(tab)}`;
  if (reason === "file_access") {
    message += ` Alternatively enable "Allow access to file URLs" for UseMac Browser Bridge in ${BROWSER_EXTENSIONS_PAGES[BROWSER_FLAVOR] || "chrome://extensions"}.`;
  }
  if (chromeMessage) {
    message += ` (Chrome: ${chromeMessage})`;
  }
  return { code: "RESTRICTED_PAGE", message };
}

function restrictedReasonFromChromeMessage(msg) {
  if (/policy/i.test(msg)) return "policy";
  if (/extensions gallery/i.test(msg)) return "extension_store";
  if (/Cannot access a [a-z]/i.test(msg)) return "browser_page";
  return null;
}

// Turns a raw Chrome error into RESTRICTED_PAGE when it comes from a page extensions may not script.
// Errors UseMac threw itself (objects with a code) pass through unchanged.
async function toRestrictedPageErrorIfNeeded(err, tabId) {
  if (!err || err.code === "RESTRICTED_PAGE" || (typeof err.code === "string" && err.code !== "EXTENSION_ERROR")) {
    return err;
  }
  const msg = typeof err === "string" ? err : String(err.message || err);
  const restrictedError = isRestrictedChromeError(msg);
  const detached = !restrictedError && DETACHED_ERROR_PATTERNS.some((re) => re.test(msg));
  if (!restrictedError && !detached) {
    return err;
  }
  const tab = await getTabOrNull(tabId);
  const urlReason = tab ? await tabRestrictionReason(tab) : null;
  if (restrictedError) {
    return restrictedPageError(tab || (tabId != null ? { id: tabId } : null), urlReason || restrictedReasonFromChromeMessage(msg) || "refused", msg);
  }
  return urlReason ? restrictedPageError(tab, urlReason) : err;
}

// Throws RESTRICTED_PAGE before anything attaches the debugger to (or groups) a tab Chrome will not let us script.
async function assertTabScriptable(tabId) {
  const tab = await getTabOrNull(tabId);
  if (!tab) return null;
  const reason = await tabRestrictionReason(tab);
  if (reason) {
    throw restrictedPageError(tab, reason);
  }
  return tab;
}

function restrictedPageFeedback(tab, reason, { activated = false } = {}) {
  const what = RESTRICTED_REASON_TEXT[reason] || RESTRICTED_REASON_TEXT.refused;
  const url = effectiveTabUrl(tab);
  const tabRef = tab?.id != null ? `Tab ${tab.id}` : "This tab";
  const diagnosis = `${tabRef} is on a page Chrome does not let extensions script (${what}${url ? `: ${url}` : ""}). ` +
    `browser_observe, browser_extract, browser_screenshot and browser_act will answer RESTRICTED_PAGE there; ` +
    `navigation and tab activation still work.`;
  const guidance = restrictedPageGuidance(tab, { activated });
  const suggestedAction = activated
    ? guidance
    : `To work on it, ${guidance}`;
  return {
    severity: "warning",
    trigger: "restricted_page",
    diagnosis,
    suggestedAction,
    source: "chrome-extension",
    latencyMs: 0
  };
}

// openURL/navigate use chrome.tabs.update and a plain wait only sleeps; every other step talks to the debugger.
function stepNeedsDebugger(step) {
  const action = step?.action;
  if (action === "openURL" || action === "navigate") return false;
  if (action === "wait") return Boolean(step.selector || step.text || hasNonEmptyMatch(step.match));
  return true;
}

// Chrome force-detaches the debugger when a tab commits a restricted page. Returns RESTRICTED_PAGE in that state
// (so steps say why instead of "Element not found"), otherwise null.
async function restrictedPageErrorIfDetached(tabId) {
  if (state.tabSessions.get(tabId)?.attached) return null;
  const tab = await getTabOrNull(tabId);
  const reason = tab ? await tabRestrictionReason(tab) : null;
  return reason ? restrictedPageError(tab, reason) : null;
}

// Stand-in for an observation on pages the extension cannot read: no elements, only the guidance above.
function restrictedPageSnapshot(tab, reason, options = {}) {
  return {
    app: {
      pid: 0,
      name: `Chrome (${state.profileName})`,
      bundleId: browserBundleId(),
      isActive: false,
      isHidden: false,
      windowTitle: tab?.title || ""
    },
    timestampMs: Date.now(),
    latencyMs: 0,
    fromHotCache: false,
    focusedElementId: null,
    elements: [],
    pageState: null,
    agentFeedback: restrictedPageFeedback(tab, reason, options)
  };
}
