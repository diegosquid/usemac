// Background work must not change what the user sees in Chrome. While UseMac drives a tab from behind, a page or
// another extension can still switch the active tab of a window (chrome.tabs.update({ active: true }), a link that
// opens a foreground tab). Chrome has no way to refuse that, so the guard puts the user's tab back.
//
// It arms only when no Chrome window has focus as an open or act starts: the user is in another app. While armed,
// and for FOCUS_GUARD_GRACE_MS after the last such request, a window whose active tab changed:
//  - goes back at once if Chrome still has no focused window (nobody can pick a tab in Chrome without focusing it);
//  - otherwise waits. Something brought Chrome to the front with it. If the daemon then puts the user's app back in
//    front (focus_guard_restore), the tab goes back too. If not, the user came to Chrome and picked the tab.
// Tabs UseMac activates itself (open with activate: true, focus_tab) are never put back.

const FOCUS_GUARD_GRACE_MS = 3000;
const FOCUS_GUARD_SETTLE_MS = 200;
const FOCUS_CACHE_TTL_MS = 30000;

const focusGuard = {
  armedRequests: new Set(),
  graceUntil: 0,
  // windowId -> the tab that was active there when the guard armed.
  baseline: new Map(),
  // windowId -> { from, to } changes made while Chrome had focus, waiting for focus_guard_restore.
  pending: new Map(),
  selfActivations: new Set(),
  restoredCount: 0
};

// Event-driven cache of Chrome's focus state and active tab per window so armFocusGuard avoids 2 sequential
// Chrome API IPCs (windows.getLastFocused + tabs.query) on every open/act.
const focusCache = {
  hasFocus: false,
  focusKnown: false,
  focusUpdatedAt: 0,
  activeTabs: new Map(), // windowId -> active tabId
  tabsKnown: false,
  tabsUpdatedAt: 0,
  dirtyWindows: new Set()
};

function focusGuardArmed() {
  return focusGuard.armedRequests.size > 0 || Date.now() < focusGuard.graceUntil;
}

// On failure, assume Chrome has focus: the guard then leaves tabs alone, which is what happened before it existed.
async function chromeHasFocus() {
  try {
    const win = await chrome.windows.getLastFocused({ windowTypes: ["normal"] });
    return Boolean(win?.focused);
  } catch (_) {
    return true;
  }
}

async function getCachedChromeFocus() {
  const now = Date.now();
  if (focusCache.focusKnown && now - focusCache.focusUpdatedAt < FOCUS_CACHE_TTL_MS) {
    return focusCache.hasFocus;
  }
  const focused = await chromeHasFocus();
  focusCache.hasFocus = focused;
  focusCache.focusKnown = true;
  focusCache.focusUpdatedAt = Date.now();
  return focused;
}

async function activeTabsByWindow() {
  const tabs = await chrome.tabs.query({ active: true });
  const byWindow = new Map();
  for (const tab of tabs) {
    if (tab.active && tab.id != null && tab.windowId != null) byWindow.set(tab.windowId, tab.id);
  }
  return byWindow;
}

// UseMac is about to make tabId the active tab of its window on purpose.
function markSelfActivation(tabId) {
  if (tabId != null) focusGuard.selfActivations.add(tabId);
}

async function armFocusGuard(requestId) {
  if (requestId == null) return false;
  const alreadyArmed = focusGuardArmed();
  const hasFocus = alreadyArmed && focusCache.focusKnown && !focusCache.hasFocus
    ? false
    : await getCachedChromeFocus();
  if (hasFocus) return false;

  const fresh = !alreadyArmed;
  if (fresh) {
    focusGuard.baseline.clear();
    focusGuard.pending.clear();
    focusGuard.selfActivations.clear();
  }
  focusGuard.armedRequests.add(requestId);

  const now = Date.now();
  const tabsCacheFresh = focusCache.tabsKnown &&
    focusCache.dirtyWindows.size === 0 &&
    (alreadyArmed || now - focusCache.tabsUpdatedAt < FOCUS_CACHE_TTL_MS);

  if (tabsCacheFresh) {
    for (const [windowId, tabId] of focusCache.activeTabs) {
      if (fresh || !focusGuard.baseline.has(windowId)) focusGuard.baseline.set(windowId, tabId);
    }
    return true;
  }

  try {
    const byWindow = await activeTabsByWindow();
    focusCache.activeTabs = new Map(byWindow);
    focusCache.tabsKnown = true;
    focusCache.tabsUpdatedAt = Date.now();
    focusCache.dirtyWindows.clear();
    for (const [windowId, tabId] of byWindow) {
      if (fresh || !focusGuard.baseline.has(windowId)) focusGuard.baseline.set(windowId, tabId);
    }
  } catch (_) {}
  return true;
}

function disarmFocusGuard(requestId) {
  if (!focusGuard.armedRequests.delete(requestId)) return;
  if (focusGuard.armedRequests.size === 0) focusGuard.graceUntil = Date.now() + FOCUS_GUARD_GRACE_MS;
}

async function putBackActiveTab(windowId, original, changedTo) {
  try {
    const current = (await chrome.tabs.query({ windowId, active: true })).find((t) => t.active && t.windowId === windowId);
    // Something else changed the window again since: leave it.
    if (!current || current.id !== changedTo) return false;
    const tab = await chrome.tabs.get(original);
    if (!tab || tab.windowId !== windowId) return false;
    await chrome.tabs.update(original, { active: true });
    focusGuard.restoredCount += 1;
    return true;
  } catch (_) {
    // The user's tab was closed meanwhile.
    return false;
  }
}

async function settleFocusGuardChange(tabId, windowId) {
  if (focusGuard.selfActivations.has(tabId)) {
    focusGuard.baseline.set(windowId, tabId);
    focusGuard.pending.delete(windowId);
    return;
  }
  const original = focusGuard.baseline.get(windowId);
  if (original == null || original === tabId) {
    focusGuard.pending.delete(windowId);
    return;
  }
  if (await chromeHasFocus()) {
    focusGuard.pending.set(windowId, { from: original, to: tabId });
    return;
  }
  focusGuard.pending.delete(windowId);
  await putBackActiveTab(windowId, original, tabId);
}

// The daemon put the user's app back in front after Chrome took focus without the user asking.
async function restoreFocusGuardTabs() {
  const pending = Array.from(focusGuard.pending.entries());
  focusGuard.pending.clear();
  let restored = 0;
  for (const [windowId, { from, to }] of pending) {
    if (await putBackActiveTab(windowId, from, to)) restored += 1;
  }
  return restored;
}

chrome.tabs.onActivated?.addListener(({ tabId, windowId }) => {
  if (windowId != null && tabId != null) {
    focusCache.activeTabs.set(windowId, tabId);
    focusCache.dirtyWindows.delete(windowId);
    if (focusCache.tabsKnown) focusCache.tabsUpdatedAt = Date.now();
  }
  if (!focusGuardArmed()) return;
  // Let the change settle: UseMac marks the tabs it activates once Chrome returns their ids, and a focus change that
  // came with this one (chrome.windows.update after tabs.update) has landed by then.
  setTimeout(() => void settleFocusGuardChange(tabId, windowId), FOCUS_GUARD_SETTLE_MS);
});

chrome.windows?.onFocusChanged?.addListener((windowId) => {
  const none = chrome.windows?.WINDOW_ID_NONE ?? -1;
  focusCache.hasFocus = windowId != null && windowId !== none;
  focusCache.focusKnown = true;
  focusCache.focusUpdatedAt = Date.now();
});

chrome.windows?.onRemoved?.addListener((windowId) => {
  if (windowId == null) return;
  focusCache.activeTabs.delete(windowId);
  focusCache.dirtyWindows.delete(windowId);
  focusGuard.baseline.delete(windowId);
  focusGuard.pending.delete(windowId);
});

chrome.tabs?.onRemoved?.addListener((tabId, removeInfo) => {
  focusGuard.selfActivations.delete(tabId);
  const winId = removeInfo?.windowId;
  if (winId != null) {
    if (focusCache.activeTabs.get(winId) === tabId) {
      focusCache.activeTabs.delete(winId);
      focusCache.dirtyWindows.add(winId);
    }
    if (focusGuard.baseline.get(winId) === tabId) {
      focusGuard.baseline.delete(winId);
    }
    return;
  }
  for (const [windowId, activeTabId] of Array.from(focusCache.activeTabs.entries())) {
    if (activeTabId === tabId) {
      focusCache.activeTabs.delete(windowId);
      focusCache.dirtyWindows.add(windowId);
    }
  }
  for (const [windowId, baselineTabId] of Array.from(focusGuard.baseline.entries())) {
    if (baselineTabId === tabId) {
      focusGuard.baseline.delete(windowId);
    }
  }
});
