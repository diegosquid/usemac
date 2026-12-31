// Owned tabs, command pipelines, and daemon and popup request dispatch.

// Tabs UseMac itself opened (new tab or new window). Only these are closed when a task completes; tabs the
// user had open (reached through tabId) are never closed. Kept in session storage so a service-worker
// restart does not forget them.
const OWNED_TABS_KEY = "usemacOwnedTabIds";
let ownedTabIdsUpdates = Promise.resolve();
let ownedTabIdsCache = null;
let ownedTabIdsLoadPromise = null;
const pendingOwnedTabIds = new Set();

// A restore, an open, and a task cleanup can arrive on different command queues.
function enqueueOwnedTabIdsUpdate(update) {
  const next = ownedTabIdsUpdates.then(update);
  ownedTabIdsUpdates = next.catch(() => {});
  return next;
}

async function loadPersistedOwnedTabIds() {
  if (ownedTabIdsCache === null) {
    if (!ownedTabIdsLoadPromise) {
      ownedTabIdsLoadPromise = (async () => {
        try {
          const stored = await chrome.storage.session.get(OWNED_TABS_KEY);
          ownedTabIdsCache = new Set(Array.isArray(stored?.[OWNED_TABS_KEY]) ? stored[OWNED_TABS_KEY] : []);
        } catch (_) {
          ownedTabIdsCache = new Set();
        } finally {
          ownedTabIdsLoadPromise = null;
        }
        return ownedTabIdsCache;
      })();
    }
    await ownedTabIdsLoadPromise;
  }
  return new Set(ownedTabIdsCache);
}

async function loadOwnedTabIds() {
  const out = await loadPersistedOwnedTabIds();
  for (const id of pendingOwnedTabIds) out.add(id);
  return out;
}

async function assertEmulationTabOwned(tabId) {
  if (!(await loadOwnedTabIds()).has(tabId)) {
    throw {
      code: "INVALID_ARGUMENT",
      message: "CDP emulation is only allowed on UseMac-owned background tabs, not user tabs or tabs merely in the UseMac group."
    };
  }
}

async function saveOwnedTabIds(ids) {
  ownedTabIdsCache = new Set(ids);
  try {
    await chrome.storage.session.set({ [OWNED_TABS_KEY]: Array.from(ownedTabIdsCache) });
  } catch (_) {}
}

function markTabOwned(tabId) {
  if (tabId == null) return Promise.resolve();
  pendingOwnedTabIds.add(tabId);
  return enqueueOwnedTabIdsUpdate(async () => {
    const ids = await loadPersistedOwnedTabIds();
    ids.add(tabId);
    pendingOwnedTabIds.delete(tabId);
    await saveOwnedTabIds(ids);
  });
}

async function forgetOwnedTab(tabId) {
  pendingOwnedTabIds.delete(tabId);
  return enqueueOwnedTabIdsUpdate(async () => {
    const ids = await loadPersistedOwnedTabIds();
    if (ids.delete(tabId)) {
      await saveOwnedTabIds(ids);
      await dissolveFinishedGroups(new Set([tabId]));
    }
  });
}

async function syncOwnedTabIdsFromDaemon(tabIds) {
  if (!Array.isArray(tabIds) || tabIds.length === 0) return;
  const candidates = new Set(tabIds.filter((id) => Number.isInteger(id) && id > 0));
  return enqueueOwnedTabIdsUpdate(async () => {
    const owned = await loadPersistedOwnedTabIds();
    const previousSize = owned.size;
    for (const id of candidates) {
      if (!owned.has(id) && await getTabOrNull(id)) owned.add(id);
    }
    if (owned.size !== previousSize) await saveOwnedTabIds(owned);
  });
}

function httpDownloadOrigin(url) {
  if (!url) return null;
  try {
    const origin = new URL(url).origin;
    return /^https?:\/\//.test(origin) ? origin : null;
  } catch (_) {
    return null;
  }
}

function downloadMatchesOrigin(download, origin) {
  return Boolean(origin) && [download.referrer, download.originalUrl, download.finalUrl, download.url]
    .some((url) => httpDownloadOrigin(url) === origin);
}

async function queryActiveDownloads() {
  if (!chrome.downloads?.search) return Array.from(state.downloads.values());
  try {
    return await searchDownloads({ state: "in_progress" }, false);
  } catch (_) {
    return null;
  }
}

function hasRunningDownloadFrom(tab, activeDownloads) {
  const origin = httpDownloadOrigin(tab.url);
  return activeDownloads.some((download) => download.state === "in_progress" &&
    (state.downloadTabById.get(download.id) === tab.id || downloadMatchesOrigin(download, origin)));
}

function tabHasActiveWork(tabId, currentRequestId) {
  const session = state.tabSessions.get(tabId);
  return Boolean((session?.activity && session.activity.requestId !== currentRequestId) || session?.privateHandoff || session?.tabIndicator?.userPaused
    || state.recorder?.tabId === tabId);
}

async function hasPersonalGroup(tab) {
  if (tab.groupId == null || tab.groupId === chrome.tabGroups.TAB_GROUP_ID_NONE) return false;
  const group = await chrome.tabGroups.get(tab.groupId);
  const record = (await taskGroups())[group.id];
  return record ? !sameGroup(group, record) || !record.members.includes(tab.id) : !(await legacyGroupIds()).has(group.id);
}

async function canReuseWorkTab(tab, expectedURL, currentRequestId) {
  if (!tab || tab.url !== expectedURL || tab.pendingUrl || tab.pinned || tabHasActiveWork(tab.id, currentRequestId) || state.userCancelledTabs.has(tab.id)
      || !(await loadOwnedTabIds()).has(tab.id)) return false;
  try {
    const [focused, personalGroup, downloads] = await Promise.all([
      chrome.windows.getLastFocused({ windowTypes: ["normal"] }),
      hasPersonalGroup(tab),
      queryActiveDownloads()
    ]);
    if (!focused || (focused.focused && tab.active && focused.id === tab.windowId) || personalGroup || !downloads) return false;
    const latest = await getTabOrNull(tab.id);
    return Boolean(latest && latest.url === expectedURL && !latest.pendingUrl
      && !latest.pinned && latest.groupId === tab.groupId
      && latest.windowId === tab.windowId && !tabHasActiveWork(tab.id, currentRequestId)
      && !(focused.focused && latest.active && focused.id === latest.windowId)
      && !hasRunningDownloadFrom(latest, downloads));
  } catch (_) {
    return false;
  }
}

// Closes the tabs UseMac opened, except: tabs listed in keepTabIds, the tab the user is looking at (active in
// the focused window) and tabs with a download still in progress. Returns what was closed and what was kept.
async function handleCloseOwnedTabsCommand(req) {
  const keep = new Set(Array.isArray(req.keepTabIds) ? req.keepTabIds.map(Number) : []);
  // closeTabIds: the finished task's own tabs. Only those close, so a tab another agent's task opened stays open.
  const only = Array.isArray(req.closeTabIds) ? new Set(req.closeTabIds.map(Number)) : null;
  const release = new Set(Array.isArray(req.releaseTabIds) ? req.releaseTabIds.map(Number) : []);
  const owned = await loadOwnedTabIds();
  const closed = [];
  const kept = [];
  let focusedWindowId = null;
  try {
    const focused = await chrome.windows.getLastFocused({ windowTypes: ["normal"] });
    if (focused?.focused) focusedWindowId = focused.id;
  } catch (_) {}
  const activeDownloads = await queryActiveDownloads();
  const finishedIds = new Set([...(only || owned)].filter(id => !keep.has(id) || release.has(id)));
  const { personalTabs, deferredTabs } = await dissolveFinishedGroups(finishedIds);
  const keepResult = (tab, reason) => {
    if (only && ["the user pinned it", "the user stopped control", "the user is looking at it", "the user moved it into their group"].includes(reason)) {
      owned.delete(tab.id);
    }
    kept.push({ tabId: tab.id, title: tab.title || "", reason });
  };
  const keepReason = (tab, windowId = focusedWindowId) => {
    if (keep.has(tab.id)) return "asked to keep";
    if (tab.pinned) return "the user pinned it";
    if (state.userCancelledTabs.has(tab.id)) return "the user stopped control";
    if (state.tabQueues.has(tab.id) || tabHasActiveWork(tab.id)) return "the tab is in use";
    if (tab.active && tab.windowId === windowId) return "the user is looking at it";
    if (!activeDownloads) return "download status unavailable";
    const observed = new Map(activeDownloads.map((download) => [download.id, download]));
    for (const download of state.downloads.values()) observed.set(download.id, download);
    return hasRunningDownloadFrom(tab, Array.from(observed.values())) ? "a download is still running" : null;
  };

  for (const tabId of owned) {
    const tab = await getTabOrNull(tabId);
    if (!tab) {
      owned.delete(tabId);
      await storeTabEmulation(tabId, null).catch(() => {});
      continue;
    }
    if (only && !only.has(tabId)) continue;
    if (deferredTabs.has(tabId)) {
      keepResult(tab, "the tab group changed");
      continue;
    }
    if (personalTabs.has(tabId)) {
      keepResult(tab, "the user moved it into their group");
      continue;
    }
    if (release.has(tabId)) {
      // Explicitly delivered tabs are no longer candidates for a later cleanup or reuse.
      owned.delete(tabId);
      kept.push({ tabId, title: tab.title || "", reason: "asked to keep" });
      continue;
    }
    let reason = keepReason(tab);
    if (reason) {
      keepResult(tab, reason);
      continue;
    }
    try {
      await withUsemacGroupLock(async () => {
        const current = await chrome.tabs.get(tabId);
        reason = keepReason(current);
        if (reason) return;
        if (current.groupId != null && current.groupId !== chrome.tabGroups.TAB_GROUP_ID_NONE) {
          if (await hasPersonalGroup(current)) {
            reason = "the user moved it into their group";
            return;
          }
          // Ungroup before closing so Chrome does not archive the empty UseMac group.
          await chrome.tabs.ungroup([tabId]);
        }
        // Downloads/user activation may arrive during the async group operations. Check again and
        // don't yield between this final decision and remove. The group lock also excludes regrouping.
        const finalTab = await chrome.tabs.get(tabId);
        if (await hasPersonalGroup(finalTab)) {
          reason = "the user moved it into their group";
          return;
        }
        let focused;
        try {
          focused = await chrome.windows.getLastFocused({ windowTypes: ["normal"] });
        } catch (_) {}
        const latest = await chrome.tabs.get(tabId);
        if (latest.groupId !== finalTab.groupId) {
          reason = "the tab group changed";
          return;
        }
        reason = focused ? keepReason(latest, focused.focused ? focused.id : null) : "window focus unavailable";
        if (!reason) await chrome.tabs.remove(tabId);
      });
      if (reason) {
        keepResult(tab, reason);
        continue;
      }
      owned.delete(tabId);
      closed.push({ tabId, title: tab.title || "" });
      await storeTabEmulation(tabId, null).catch(() => {});
    } catch (err) {
      kept.push({ tabId, title: tab.title || "", reason: String(err?.message || err) });
    }
  }
  await saveOwnedTabIds(owned);
  return {
    type: "response",
    id: req.id,
    ok: true,
    tabId: null,
    profileName: state.profileName,
    url: null,
    title: null,
    closedTabs: closed,
    keptTabs: kept,
    snapshot: null,
    actionResult: null,
    error: null
  };
}

function createUsemacWindow(url) {
  // focused: false keeps the user's current window in front.
  return chrome.windows.create({ url, focused: false, type: "normal" });
}

// open with tabId, an empty url and activate: true. Pure tab management: no navigation, no debugger, and the
// tab is not moved into the UseMac group (it usually is the user's own tab).
async function handleActivateTabCommand(req) {
  const tab = await resolveTargetTab(req.tabId);
  markSelfActivation(tab.id);
  const updated = (await chrome.tabs.update(tab.id, { active: true })) || tab;
  const current = (await getTabOrNull(tab.id)) || updated;
  const reason = await tabRestrictionReason(current);
  return {
    type: "response",
    id: req.id,
    ok: true,
    tabId: current.id ?? tab.id,
    windowId: current.windowId ?? null,
    profileName: state.profileName,
    url: current.url || null,
    title: current.title || null,
    restricted: reason ? true : undefined,
    activated: true,
    snapshot: reason ? restrictedPageSnapshot(current, reason, { activated: true }) : null,
    actionResult: null,
    error: null
  };
}

function collectBatchNetworkErrors(session, sinceMs) {
  if (!session || !Array.isArray(session.networkErrors) || session.networkErrors.length === 0) {
    return null;
  }
  const out = [];
  const seen = new Set();
  for (const err of session.networkErrors) {
    if (err.timestampMs < sinceMs) continue;
    const statusPart = err.status > 0
      ? `${err.status}${err.statusText ? " " + err.statusText : ""}`
      : (err.statusText || "failed");
    const line = `${err.method || "GET"} ${err.url || "(unknown)"} -> ${statusPart}`;
    if (!seen.has(line)) {
      seen.add(line);
      out.push(line);
    }
    if (out.length >= 15) break;
  }
  return out.length > 0 ? out : null;
}

function collectBatchConsoleErrors(session, sinceSeq) {
  const lines = new Set();
  for (const entry of session.consoleErrors) {
    if (entry.seq <= sinceSeq) continue;
    const source = entry.source === "exception" ? "exception" : "console.error";
    lines.add(`[${source}] ${entry.text}`);
    if (lines.size >= 15) break;
  }
  return lines.size ? Array.from(lines) : null;
}

function addBatchConsoleErrors(actionResult, session, sinceSeq) {
  const consoleErrors = collectBatchConsoleErrors(session, sinceSeq);
  if (consoleErrors) actionResult.consoleErrors = consoleErrors;
  return actionResult;
}

function stepsReferenceElementId(steps) {
  if (!Array.isArray(steps)) return false;
  for (const st of steps) {
    if (!st || typeof st !== "object") continue;
    if (typeof st.elementId === "string" && st.elementId.trim()) return true;
    if (typeof st.toElementId === "string" && st.toElementId.trim()) return true;
    if (Array.isArray(st.fields) && st.fields.some((f) => typeof f?.elementId === "string" && f.elementId.trim())) return true;
  }
  return false;
}

function shouldDeferStepSettle(steps, index, batchDeferSettle = undefined) {
  const step = steps[index];
  if (!step) return false;
  if (step.deferSettle === true) return true;
  if (step.deferSettle === false) return false;
  if (batchDeferSettle === false) return false;
  const deferrable = ["click", "doubleClick", "rightClick", "hover", "fillForm"].includes(step.action);
  if (batchDeferSettle === true) {
    return deferrable;
  }
  if (index >= steps.length - 1) return false;
  const nextStep = steps[index + 1];
  if (!nextStep) return false;
  // Auto-defer intermediate settle before rapid input/wait steps that don't require a fresh frame first.
  if (deferrable) {
    return ["type", "pressKey", "wait", "waitFor", "focus"].includes(nextStep.action);
  }
  return false;
}

async function flushDeferredBatchSettle(tabId) {
  if (typeof waitForAXQuiet === "function") {
    await waitForAXQuiet(tabId, { maxWaitMs: 120 }).catch(() => {});
  } else {
    await waitForAnimationFrames(tabId, 30);
  }
}

async function runActionStepsPipeline(tabId, steps, {
  stopOnError = true,
  cancelToken = null,
  captureSemanticTargets = false,
  deferSettle: batchDeferSettle = undefined
} = {}) {
  const stepResults = [];
  let allSucceeded = true;
  let cancelled = false;
  let hadDeferredSettle = false;

  const clicks = [];
  try {
    for (let i = 0; i < steps.length; i++) {
      if (isCancelled(tabId, cancelToken)) {
        allSucceeded = false;
        cancelled = true;
        for (let j = i; j < steps.length; j++) {
          stepResults.push({
            index: j,
            action: steps[j]?.action,
            success: false,
            mechanism: "cancelled",
            latencyMs: 0,
            message: CANCELLED_MESSAGE
          });
        }
        break;
      }

      const step = steps[i];
      const stepStart = performance.now();
      resetIdleTimer(tabId);

      try {
        await waitIfTabUserPaused(tabId, cancelToken);
        if (stepNeedsDebugger(step)) {
          const blocked = await restrictedPageErrorIfDetached(tabId);
          if (blocked) throw blocked;
        }
        // Flush deferred settle right before read/verify steps (assert, extract).
        if (hadDeferredSettle && (step.action === "assert" || step.action === "extract")) {
          await flushDeferredBatchSettle(tabId);
          hadDeferredSettle = false;
        }
        const deferSettle = shouldDeferStepSettle(steps, i, batchDeferSettle);
        const previousClickCount = clicks.length;
        const outcome = await executeActionStep(tabId, step, cancelToken, clicks, {
          captureSemanticTargets,
          deferSettle
        });
        if (outcome.deferredSettle) {
          hadDeferredSettle = true;
        } else if (["openURL", "navigate", "waitFor", "assert", "extract"].includes(step.action)) {
          hadDeferredSettle = false;
        }
        const entry = {
          index: i,
          action: step.action,
          success: true,
          mechanism: outcome.mechanism,
          latencyMs: Math.round((performance.now() - stepStart) * 100) / 100,
          message: outcome.message ?? null,
          scrollDeltaX: outcome.scrollDeltaX ?? null,
          scrollDeltaY: outcome.scrollDeltaY ?? null,
          blockedWarning: outcome.blockedWarning ?? null,
          downloadPath: outcome.downloadPath ?? null
        };
        if (outcome.resolvedElementId) {
          entry.resolvedElementId = outcome.resolvedElementId;
        }
        if (outcome.resolvedSemanticTarget) entry.resolvedSemanticTarget = outcome.resolvedSemanticTarget;
        if (outcome.extractResult) entry.extractResult = outcome.extractResult;
        if (outcome.effect != null) entry.effect = outcome.effect;
        if (outcome.warning != null) entry.warning = outcome.warning;
        stepResults.push(entry);
        if (clicks.length > previousClickCount) {
          const click = clicks[clicks.length - 1];
          click.stepIndex = i;
          click.hasDownload = Boolean(entry.downloadPath);
        }
      } catch (err) {
        if (err?.code === "URL_BLOCKED") {
          throw err;
        }
        if (err?.code === "CANCELLED" || isCancelled(tabId, cancelToken)) {
          allSucceeded = false;
          cancelled = true;
          stepResults.push({
            index: i,
            action: step.action,
            success: false,
            mechanism: "cancelled",
            latencyMs: Math.round((performance.now() - stepStart) * 100) / 100,
            message: CANCELLED_MESSAGE
          });
          for (let j = i + 1; j < steps.length; j++) {
            stepResults.push({
              index: j,
              action: steps[j]?.action,
              success: false,
              mechanism: "cancelled",
              latencyMs: 0,
              message: CANCELLED_MESSAGE
            });
          }
          break;
        }
        // A step that navigated onto a restricted page makes Chrome detach the debugger; say so instead of
        // reporting "Debugger is not attached" for the next step.
        let mapped = await toRestrictedPageErrorIfNeeded(err, tabId);
        if (mapped?.code !== "RESTRICTED_PAGE" && stepNeedsDebugger(step)) {
          mapped = (await restrictedPageErrorIfDetached(tabId)) || mapped;
        }
        const restricted = mapped?.code === "RESTRICTED_PAGE";

        // Resilient optional step: skip cleanly and continue unless blocked by security/restriction.
        if (step?.optional === true && !restricted) {
          stepResults.push({
            index: i,
            action: step.action,
            success: true,
            skipped: true,
            mechanism: "optional-skipped",
            latencyMs: Math.round((performance.now() - stepStart) * 100) / 100,
            message: err?.message || String(err)
          });
          continue;
        }

        allSucceeded = false;
        stepResults.push({
          index: i,
          action: step.action,
          success: false,
          mechanism: restricted ? "restricted-page" : "cdp-error",
          latencyMs: Math.round((performance.now() - stepStart) * 100) / 100,
          message: restricted ? mapped.message : (err?.message || String(err)),
          errorCode: restricted ? "RESTRICTED_PAGE" : (typeof err?.code === "string" ? err.code : null)
        });
        if (stopOnError) {
          break;
        }
      }
    }

    if (hadDeferredSettle && !cancelled && !isCancelled(tabId, cancelToken)) {
      await flushDeferredBatchSettle(tabId);
    }

    // Match downloads that began during an existing wait to the preceding click, without adding another wait.
    for (let i = 0; i < clicks.length && !isCancelled(tabId, cancelToken); i++) {
      const click = clicks[i];
      if (click.stepIndex == null || click.hasDownload) continue;
      const endSequence = clicks[i + 1]?.creationSequence;
      for (const download of clickDownloads(click, endSequence)) {
        if (download.state !== "complete") continue;
        let path = completedDownloadPath(download);
        if (!download.filename) {
          await refreshDownload(download.id);
          if (isCancelled(tabId, cancelToken)) break;
          const refreshed = clickDownloads(click, endSequence).find((d) => d.id === download.id);
          path = completedDownloadPath(refreshed);
        }
        if (!path) continue;
        const entry = stepResults[click.stepIndex];
        const navigationNote = entry.mechanism === "cdp-mouse (navigated)" && entry.message;
        entry.mechanism = "cdp-mouse (download)";
        entry.downloadPath = path;
        entry.effect = "changed";
        entry.warning = null;
        entry.message = navigationNote ? `Navigated to ${navigationNote} · Download complete: ${path}` : `Download complete: ${path}`;
        break;
      }
    }
  } finally {
    for (const click of clicks) state.activeDownloadClicks.delete(click);
  }

  return { stepResults, allSucceeded, cancelled };
}

function requestDialogPolicy(req) {
  const action = req.dialogAction == null ? null : String(req.dialogAction).toLowerCase();
  if (action !== null && action !== "accept" && action !== "dismiss") {
    throw { code: "INVALID_REQUEST", message: 'dialogAction must be "accept" or "dismiss".' };
  }
  const promptText = req.dialogPromptText == null ? null : String(req.dialogPromptText);
  return action !== null || promptText !== null ? { action, promptText } : null;
}

async function withDialogCapture(session, policy, run) {
  const dialogs = [];
  const startedAt = performance.now();
  session.dialogPolicy = policy;
  session.batchDialogs = dialogs;
  try {
    const response = await run();
    if (!dialogs.length) return response;

    const actionResult = response.actionResult ??= {
      success: response.ok,
      totalLatencyMs: Math.round((performance.now() - startedAt) * 100) / 100,
      stepResults: [],
      observation: response.snapshot
    };
    actionResult.dialogs = dialogs.map(({ autoDefault, ...dialog }) => dialog);
    for (const snapshot of new Set([response.snapshot, actionResult.observation])) {
      if (snapshot) snapshot.pageState = pageStateWithLastDialog(snapshot.pageState, session);
    }
    const dismissed = dialogs.find((d) => d.autoDefault && !d.accepted && (d.type === "confirm" || d.type === "prompt"));
    if (dismissed && !actionResult.agentFeedback) {
      actionResult.agentFeedback = {
        severity: "warning",
        trigger: "js_dialog_dismissed",
        diagnosis: `Dismissed ${dismissed.type} dialog ("${dismissed.message}") by default.`,
        suggestedAction: 'Pass dialogAction: "accept" (and dialogPromptText for prompts) if you intended to confirm this dialog.',
        source: "cdp-dialog",
        latencyMs: 0.1
      };
    }
    return response;
  } finally {
    session.dialogPolicy = null;
    session.batchDialogs = null;
  }
}

async function handleOpenCommand(req, cancelToken = null) {
  const dialogPolicy = requestDialogPolicy(req);
  const targetUrl = typeof req.url === "string" ? req.url.trim() : "";
  const activate = req.activate === true;
  const newWindow = req.newWindow === true;
  const emulation = req.emulation === undefined ? null : validateTabEmulation(req.emulation);
  if (emulation && req.tabId != null) await assertEmulationTabOwned(req.tabId);

  if (!targetUrl) {
    if (!emulation && req.tabId != null && activate && !newWindow) {
      return { ...(await handleActivateTabCommand(req)), createdTab: false };
    }
    throw {
      code: "INVALID_ARGUMENT",
      message: "open requires url. To only switch to a tab, pass tabId with url \"\" and activate: true."
    };
  }
  if (newWindow && req.tabId != null) {
    throw {
      code: "INVALID_ARGUMENT",
      message: "newWindow opens the URL in a new UseMac window and cannot be combined with tabId."
    };
  }
  assertAllowedUrl(targetUrl);
  if (emulation && restrictedPageReason(targetUrl)) {
    throw { code: "INVALID_ARGUMENT", message: "CDP emulation requires a scriptable destination." };
  }

  // Enforce URL rule on any inline navigation steps before opening the tab.
  const openSteps = Array.isArray(req.steps) ? req.steps : [];
  for (const st of openSteps) {
    if (st && (st.action === "openURL" || st.action === "navigate")) {
      assertAllowedUrl(st.url || st.text);
    }
  }

  const workTab = !newWindow && req.tabId == null && req.newTab !== false
    && Number.isInteger(req.workTab?.tabId) && typeof req.workTab.url === "string" ? req.workTab : null;
  // New scriptable tabs start blank so Page.enable is listening before the site's first script runs.
  const createUrl = restrictedPageReason(targetUrl) ? targetUrl : "about:blank";

  // Narrow state.openQueue strictly to tab acquisition (workTab reuse check + tabs.create + in-memory ownedTabIds
  // + queueing onto state.tabQueues). Release openQueue IMMEDIATELY once tab.id is known so navigation,
  // waitForTabLoad, ensureStreaming, observeTab, and inline steps run concurrently across tabs!
  const acquired = await enqueueOpenCommand(async () => {
    if (isCancelled(req.tabId ?? null, cancelToken)) throw CANCELLED_ERROR;
    let tab = null;
    let createdByUsemac = false;
    // Call canReuseWorkTab ONCE per open (not 3 separate times).
    if (workTab && !state.tabQueues.has(workTab.tabId)) {
      const existing = await getTabOrNull(workTab.tabId);
      if (await canReuseWorkTab(existing, workTab.url, req.id)) tab = existing;
    }
    if (isCancelled(req.tabId ?? null, cancelToken)) throw CANCELLED_ERROR;
    if (!tab && newWindow) {
      const createdWin = await createUsemacWindow(createUrl);
      tab = createdWin?.tabs?.[0];
      if (!tab) {
        throw { code: "WINDOW_ERROR", message: "Failed to create a UseMac Chrome window." };
      }
      createdByUsemac = true;
    } else if (!tab) {
      const windows = await chrome.windows.getAll({ windowTypes: ["normal"] });
      if (isCancelled(req.tabId ?? null, cancelToken)) throw CANCELLED_ERROR;
      if (windows.length === 0) {
        const createdWin = await createUsemacWindow(createUrl);
        tab = createdWin?.tabs?.[0];
        if (!tab) {
          throw { code: "WINDOW_ERROR", message: "Failed to create background Chrome window." };
        }
        createdByUsemac = true;
      } else {
        const targetWin = windows.find((w) => w.focused) || windows[0];
        if (req.newTab !== false && req.tabId == null) {
          tab = await chrome.tabs.create({
            windowId: targetWin.id,
            url: createUrl,
            active: activate
          });
          if (activate) markSelfActivation(tab?.id);
          createdByUsemac = true;
        } else {
          tab = await resolveTargetTab(req.tabId);
        }
      }
    }

    const ownedPersist = createdByUsemac ? markTabOwned(tab.id) : Promise.resolve();
    // Enqueue onto per-tab queue BEFORE releasing openQueue so concurrent opens see tabQueues.has(tab.id).
    const attempt = enqueueTabCommand(tab.id, async () => {
      if (isCancelled(tab.id, cancelToken)) throw CANCELLED_ERROR;
      if (emulation && !createdByUsemac) await assertEmulationTabOwned(tab.id);
      if (state.tabSessions.get(tab.id)?.privateHandoff) throw CANCELLED_ERROR;
      state.userCancelledTabs.delete(tab.id);
      const needsNavigation = !createdByUsemac || createUrl !== targetUrl;
      const armDialogs = state.tabSessions.get(tab.id)?.attached
        || !restrictedPageReason(targetUrl) || (!createdByUsemac && dialogPolicy?.action != null);
      const session = startTabActivity(tab.id, req.id, req.agentName);
      try {
        const run = async () => {
          const result = await navigateAndObserveOpenTab(req, tab, targetUrl, {
            openSteps, needsNavigation, armDialogs, createdByUsemac, cancelToken
          });
          await ownedPersist;
          return result;
        };
        return await (armDialogs ? withDialogCapture(session, dialogPolicy, run) : run());
      } finally {
        endTabActivity(session, req.id);
      }
    });
    // Return a plain wrapper object so Promise chaining does NOT await `attempt` inside openQueue!
    return { tab, createdByUsemac, attempt };
  });

  try {
    return await acquired.attempt;
  } catch (error) {
    throw {
      code: error?.code,
      message: error?.message || String(error),
      ...(acquired.createdByUsemac ? { tabId: acquired.tab.id, createdTab: true } : {})
    };
  }
}

function moreRestrictiveSiteRule(a, b) {
  const rank = { allowed: 0, ask: 1, readOnly: 2, denied: 3 };
  return (rank[b] || 0) > (rank[a] || 0) ? b : a;
}

function hasGovernedSiteRules(rules) {
  if (!rules || typeof rules !== "object") return false;
  return rules.mode === "allow"
    || (Array.isArray(rules.deniedSites) && rules.deniedSites.length > 0)
    || (Array.isArray(rules.readOnlySites) && rules.readOnlySites.length > 0)
    || (Array.isArray(rules.askSites) && rules.askSites.length > 0);
}

async function navigateAndObserveOpenTab(req, tab, targetUrl, {
  openSteps, needsNavigation, armDialogs, createdByUsemac, cancelToken
}) {
  const openSession = getOrCreateTabSession(tab.id);
  const consoleSeqStart = openSession.consoleSeq;
  const openStart = performance.now();
  let emulationApplied = false;
  const preNavRule = evaluateSiteRule(targetUrl, state.siteRules);

  if (needsNavigation) {
    if (req.tabId != null) await waitIfTabUserPaused(tab.id, cancelToken);
    if (isCancelled(tab.id, cancelToken)) throw CANCELLED_ERROR;

    // Attach while still on the previous document so beforeunload cannot block tabs.update.
    // For newly created tabs, `tab` is already fresh (`about:blank`); avoid a redundant chrome.tabs.get IPC.
    const current = createdByUsemac ? tab : ((await getTabOrNull(tab.id)) || tab);
    if (armDialogs && !(await tabRestrictionReason(current))) {
      try {
        await ensureAttached(tab.id);
      } catch (err) {
        // The old page may become restricted between our check and debugger attachment.
        // Still let the explicit navigation leave it.
        const mapped = await toRestrictedPageErrorIfNeeded(err, tab.id);
        if (mapped?.code !== "RESTRICTED_PAGE") throw err;
      }
    }
    if (isCancelled(tab.id, cancelToken)) throw CANCELLED_ERROR;
    const attachedSession = state.tabSessions.get(tab.id);
    if (req.emulation !== undefined && attachedSession?.attached && preNavRule === "allowed") {
      await applyTabEmulation(tab.id, attachedSession, req.emulation, { allowUnpersistedOwner: createdByUsemac });
      emulationApplied = true;
    }
    if (isCancelled(tab.id, cancelToken) || getOrCreateTabSession(tab.id).privateHandoff) throw CANCELLED_ERROR;
    if (createdByUsemac && current.url === "about:blank" && state.tabSessions.get(tab.id)?.attached) {
      // The blank document is only there to arm dialog capture. Do not leave it in the tab's history.
      const result = await sendCDP(tab.id, "Runtime.evaluate", {
        expression: `location.replace(${JSON.stringify(targetUrl)})`
      });
      if (result.exceptionDetails) throw new Error("Could not navigate the new Chrome tab.");
    } else {
      const update = { url: targetUrl };
      if (!createdByUsemac && req.activate === true) {
        update.active = true;
        markSelfActivation(tab.id);
      }
      tab = await chrome.tabs.update(tab.id, update);
    }
  }
  if (createdByUsemac) await groupNewWorkTab(tab, req.taskGroup, targetUrl);
  const loaded = await waitForTabLoad(tab.id, 3000);
  const current = loaded || tab;
  // Remember the tab even when no debugger attaches below (restricted pages), so commands without a tabId find
  // it. Set after the load: Chrome's forced detach during navigation onto a restricted page clears lastTabId.
  state.lastTabId = tab.id;

  // Navigation worked, but Chrome will not let the debugger in (and would detach it if it were attached):
  // answer without streaming or observing, with guidance for native Accessibility instead.
  const restrictedResponse = (tabNow, reason, actionResult = null) => ({
    type: "response",
    id: req.id,
    ok: true,
    tabId: tab.id,
    windowId: tabNow.windowId ?? tab.windowId ?? null,
    profileName: state.profileName,
    url: tabNow.url || targetUrl,
    title: tabNow.title || "",
    createdTab: Boolean(createdByUsemac),
    restricted: true,
    snapshot: actionResult ? null : restrictedPageSnapshot(tabNow, reason),
    actionResult,
    error: null
  });
  const restriction = await tabRestrictionReason(current);
  if (restriction) {
    return restrictedResponse(current, restriction);
  }

  // Evaluate synced TargetRules against the final tab URL (including pendingUrl) and preNavRule before running inline mutations.
  const rawTabUrl = effectiveTabUrl(current);
  const unresolvedBlank = targetUrl !== "about:blank" && (!rawTabUrl || rawTabUrl === "about:blank");
  const committedUrl = rawTabUrl || targetUrl;
  const stillNavigating = Boolean(unresolvedBlank || current?.status === "loading" || current?.pendingUrl);
  let effectiveRule = moreRestrictiveSiteRule(preNavRule, evaluateSiteRule(committedUrl, state.siteRules));
  if (current?.url && current.url !== committedUrl) {
    effectiveRule = moreRestrictiveSiteRule(effectiveRule, evaluateSiteRule(current.url, state.siteRules));
  }
  if (effectiveRule !== "denied" && openSteps.length > 0 && state.siteRules) {
    for (const st of openSteps) {
      if (st && (st.action === "openURL" || st.action === "navigate")) {
        effectiveRule = moreRestrictiveSiteRule(effectiveRule, evaluateSiteRule(st.url || st.text, state.siteRules));
      }
    }
  }
  const hasInlineMutations = req.emulation !== undefined || req.autoDismissOverlays === true || openSteps.length > 0;
  const deferForPendingNavigation = hasInlineMutations && stillNavigating && hasGovernedSiteRules(state.siteRules);
  let deferredMutationsForRule = null;
  if (effectiveRule !== "allowed" || deferForPendingNavigation) {
    if (emulationApplied) {
      await applyTabEmulation(tab.id, openSession, { preset: "reset" }, { allowUnpersistedOwner: createdByUsemac }).catch(() => {});
      emulationApplied = false;
    }
    // Denied destination: do not stream, observe, or execute inline mutations — Swift enforces TARGET_BLOCKED.
    if (effectiveRule === "denied") {
      return {
        type: "response",
        id: req.id,
        ok: true,
        tabId: tab.id,
        windowId: current.windowId ?? tab.windowId ?? null,
        profileName: state.profileName,
        url: unresolvedBlank ? targetUrl : committedUrl,
        title: current.title || "",
        createdTab: Boolean(createdByUsemac),
        deferredMutationsForRule: "denied",
        screenshotBase64: null,
        screenshotWidth: null,
        screenshotHeight: null,
        snapshot: null,
        actionResult: null,
        error: null
      };
    }
    if (hasInlineMutations) {
      if (effectiveRule !== "allowed") {
        deferredMutationsForRule = effectiveRule;
      } else {
        // Navigation did not finish settling before waitForTabLoad timed out while site rules are active:
        // conservatively defer inline mutations so Swift validates the final committed URL before acting.
        deferredMutationsForRule = Array.isArray(state.siteRules?.askSites) && state.siteRules.askSites.length > 0
          ? "ask"
          : "loading";
      }
    }
  }

  const runEmulation = req.emulation !== undefined && !emulationApplied && !deferredMutationsForRule;
  const runAutoDismiss = req.autoDismissOverlays === true && !deferredMutationsForRule;
  const effectiveOpenSteps = deferredMutationsForRule ? [] : openSteps;

  let tabInfo = current;
  let snapshot = null;
  let overlayHighConfidence = false;
  let actionResult = null;
  let screenshotBase64 = null;
  let screenshotWidth = null;
  let screenshotHeight = null;
  const openObserveOpts = {
    includeText: req.includeText !== false,
    includeTables: req.includeTables !== false,
    includeOffscreen: req.includeOffscreen === true,
    filter: req.filter || null,
    returnDiffOnly: req.returnDiffOnly === true,
    observationMode: req.observationMode || null,
    includeScreenshot: req.includeScreenshot === true || req.returnImageContent === true,
    fullResolution: req.fullResolution === true,
    viewportWidth: req.viewportWidth,
    viewportHeight: req.viewportHeight,
    ...(typeof req.preferCdpAx === "boolean" ? { preferCdpAx: req.preferCdpAx } : {})
  };

  try {
    if (runEmulation) {
      await ensureAttached(tab.id);
      await applyTabEmulation(tab.id, getOrCreateTabSession(tab.id), req.emulation, { allowUnpersistedOwner: createdByUsemac });
    }
    if (req.stream !== false) {
      await ensureStreaming(tab.id);
    } else {
      await ensureAttached(tab.id);
      resetIdleTimer(tab.id);
    }

    // Skip the redundant pre-step observeTab when inline steps don't need autoDismissOverlays or explicit @bN refs!
    const skipPreStepObserve = effectiveOpenSteps.length > 0 && !runAutoDismiss && !stepsReferenceElementId(effectiveOpenSteps);
    if (!skipPreStepObserve) {
      const initial = await observeTab(
        tab.id,
        req.maxElements || 280,
        effectiveOpenSteps.length > 0
          ? {
              includeText: false,
              includeTables: false,
              includeOffscreen: req.includeOffscreen === true,
              observationMode: "interactive",
              ...(typeof req.preferCdpAx === "boolean" ? { preferCdpAx: req.preferCdpAx } : {})
            }
          : openObserveOpts
      );
      tabInfo = initial.tab || tabInfo;
      snapshot = initial.snapshot;
      overlayHighConfidence = initial.overlayHighConfidence;
      screenshotBase64 = initial.screenshotBase64;
      screenshotWidth = initial.screenshotWidth;
      screenshotHeight = initial.screenshotHeight;
    }

    // Auto-dismiss high-confidence cookie/consent overlay if requested.
    if (runAutoDismiss && overlayHighConfidence) {
      const ov = snapshot?.pageState?.blockingOverlay;
      if (ov && (ov.closeElementId || (Number.isFinite(ov.closeX) && Number.isFinite(ov.closeY)))) {
        await waitIfTabUserPaused(tab.id, cancelToken);
        try {
          await executeActionStep(tab.id, {
            action: "click",
            elementId: ov.closeElementId || undefined,
            x: ov.closeElementId ? undefined : ov.closeX,
            y: ov.closeElementId ? undefined : ov.closeY
          }, cancelToken);
          await waitForAnimationFrames(tab.id, 40);
          if (effectiveOpenSteps.length === 0) {
            const refreshed = await observeTab(tab.id, req.maxElements || 280, openObserveOpts);
            tabInfo = refreshed.tab || tabInfo;
            snapshot = refreshed.snapshot;
            screenshotBase64 = refreshed.screenshotBase64;
            screenshotWidth = refreshed.screenshotWidth;
            screenshotHeight = refreshed.screenshotHeight;
          }
        } catch (err) {
          if (err?.code === "CANCELLED") throw err;
        }
      }
    }

    // Inline steps execution right inside browser_open!
    if (effectiveOpenSteps.length > 0) {
      const batchStart = performance.now();
      const batchStartWallMs = Date.now();
      const session = getOrCreateTabSession(tab.id);
      const { stepResults, allSucceeded, cancelled } = await runActionStepsPipeline(tab.id, effectiveOpenSteps, {
        stopOnError: req.stopOnError !== false,
        cancelToken,
        captureSemanticTargets: req.captureSemanticTargets === true,
        deferSettle: typeof req.deferSettle === "boolean" ? req.deferSettle : undefined
      });

      if (cancelled || isCancelled(tab.id, cancelToken)) {
        const totalLatencyMs = Math.round((performance.now() - batchStart) * 100) / 100;
        return {
          type: "response",
          id: req.id,
          ok: false,
          tabId: tab.id,
          windowId: tabInfo?.windowId ?? current.windowId ?? null,
          profileName: state.profileName,
          url: session.url || targetUrl,
          title: session.title || "",
          createdTab: Boolean(createdByUsemac),
          snapshot: null,
          actionResult: addBatchConsoleErrors({
            success: false,
            totalLatencyMs,
            stepResults,
            observation: null
          }, openSession, consoleSeqStart),
          error: { code: "CANCELLED", message: CANCELLED_MESSAGE }
        };
      }

      const finalTab = await getTabOrNull(tab.id);
      const finalRestriction = finalTab ? await tabRestrictionReason(finalTab) : null;
      if (finalRestriction) {
        const totalLatencyMs = Math.round((performance.now() - batchStart) * 100) / 100;
        return restrictedResponse(finalTab, finalRestriction, addBatchConsoleErrors({
          success: allSucceeded,
          totalLatencyMs,
          stepResults,
          observation: null,
          agentFeedback: restrictedPageFeedback(finalTab, finalRestriction)
        }, openSession, consoleSeqStart));
      }

      const finalObs = await observeTab(tab.id, req.maxElements || 280, {
        ...openObserveOpts,
        observationMode: req.observationMode || (req.returnDiffOnly === true ? "delta" : "full")
      });
      tabInfo = finalObs.tab || tabInfo;
      snapshot = finalObs.snapshot;
      screenshotBase64 = finalObs.screenshotBase64;
      screenshotWidth = finalObs.screenshotWidth;
      screenshotHeight = finalObs.screenshotHeight;
      if (!screenshotBase64) {
        schedulePreviewFrame(tab.id);
      }

      const totalLatencyMs = Math.round((performance.now() - batchStart) * 100) / 100;
      const networkErrors = collectBatchNetworkErrors(session, batchStartWallMs);
      actionResult = {
        success: allSucceeded,
        totalLatencyMs,
        stepResults,
        observation: snapshot
      };
      if (networkErrors) actionResult.networkErrors = networkErrors;
    }
  } catch (err) {
    // Still loading when we checked, then landed on (or redirected to) a restricted page.
    const mapped = await toRestrictedPageErrorIfNeeded(err, tab.id);
    if (mapped?.code !== "RESTRICTED_PAGE") {
      throw err;
    }
    const latest = (await getTabOrNull(tab.id)) || current;
    return restrictedResponse(latest, (await tabRestrictionReason(latest)) || "refused");
  }
  resetIdleTimer(tab.id);
  if (actionResult || collectBatchConsoleErrors(openSession, consoleSeqStart)) {
    actionResult = addBatchConsoleErrors(actionResult || {
      success: true,
      totalLatencyMs: Math.round((performance.now() - openStart) * 100) / 100,
      stepResults: [],
      observation: snapshot
    }, openSession, consoleSeqStart);
  }

  const tabInfoUrl = effectiveTabUrl(tabInfo);
  const useCommittedPending = Boolean(current?.pendingUrl && (!tabInfoUrl || tabInfoUrl === current.url));
  const finalUrl = useCommittedPending
    ? committedUrl
    : ((tabInfoUrl && (tabInfoUrl !== "about:blank" || targetUrl === "about:blank")) ? tabInfoUrl : committedUrl);

  return {
    type: "response",
    id: req.id,
    ok: true,
    tabId: tab.id,
    windowId: tabInfo?.windowId ?? current.windowId ?? null,
    profileName: state.profileName,
    url: finalUrl,
    title: tabInfo?.title || snapshot?.app?.windowTitle || "",
    createdTab: Boolean(createdByUsemac),
    ...(deferredMutationsForRule ? { deferredMutationsForRule } : {}),
    screenshotBase64: screenshotBase64 || null,
    screenshotWidth: screenshotWidth ?? null,
    screenshotHeight: screenshotHeight ?? null,
    snapshot,
    actionResult,
    error: null
  };
}

async function handleObserveCommand(req, preResolvedTab = null) {
  const tab = preResolvedTab || await resolveTargetTab(req.tabId);
  await assertTabScriptable(tab);
  const session = getOrCreateTabSession(tab.id);
  await ensureStreaming(tab.id);
  const { tab: tabInfo, snapshot, screenshotBase64, screenshotWidth, screenshotHeight } = await observeTab(tab.id, req.maxElements || 280, {
    includeText: req.includeText !== false,
    includeTables: req.includeTables !== false,
    includeOffscreen: req.includeOffscreen === true,
    filter: req.filter || null,
    returnDiffOnly: req.returnDiffOnly === true,
    observationMode: req.observationMode || null,
    includeScreenshot: req.includeScreenshot === true || req.returnImageContent === true,
    fullResolution: req.fullResolution === true,
    viewportWidth: req.viewportWidth,
    viewportHeight: req.viewportHeight,
    ...(typeof req.preferCdpAx === "boolean" ? { preferCdpAx: req.preferCdpAx } : {})
  });
  resetIdleTimer(tab.id);

  return {
    type: "response",
    id: req.id,
    ok: true,
    tabId: tab.id,
    profileName: state.profileName,
    url: tabInfo?.url || session.url,
    title: tabInfo?.title || session.title,
    snapshot,
    screenshotBase64: screenshotBase64 || null,
    screenshotWidth: screenshotWidth ?? null,
    screenshotHeight: screenshotHeight ?? null,
    actionResult: null,
    error: null
  };
}

async function handleActCommand(req, preResolvedTab = null, cancelToken = null) {
  const dialogPolicy = requestDialogPolicy(req);
  const tab = preResolvedTab || await resolveTargetTab(req.tabId);
  if (req.emulation !== undefined) {
    await assertEmulationTabOwned(tab.id);
    validateTabEmulation(req.emulation);
  }
  await assertTabScriptable(tab);
  const session = getOrCreateTabSession(tab.id);
  return withDialogCapture(session, dialogPolicy, () => executeActBatch(req, tab, session, cancelToken));
}

async function executeActBatch(req, tab, session, cancelToken) {
  const consoleSeqStart = session.consoleSeq;
  if (req.emulation !== undefined) {
    await ensureAttached(tab.id);
    await applyTabEmulation(tab.id, session, req.emulation);
  }
  await ensureStreaming(tab.id);

  const steps = Array.isArray(req.steps) ? req.steps : [];
  const stopOnError = req.stopOnError !== false;
  const returnObservation = req.returnObservation !== false;
  const wantScreenshot = req.includeScreenshot === true || req.returnImageContent === true;

  const batchStart = performance.now();
  const batchStartWallMs = Date.now();
  const { stepResults, allSucceeded, cancelled } = await runActionStepsPipeline(tab.id, steps, {
    stopOnError,
    cancelToken,
    captureSemanticTargets: req.captureSemanticTargets === true,
    deferSettle: typeof req.deferSettle === "boolean" ? req.deferSettle : undefined
  });

  if (cancelled || isCancelled(tab.id, cancelToken)) {
    const totalLatencyMs = Math.round((performance.now() - batchStart) * 100) / 100;
    return {
      type: "response",
      id: req.id,
      ok: false,
      tabId: tab.id,
      profileName: state.profileName,
      url: session.url || tab.url || null,
      title: session.title || tab.title || null,
      screenshotBase64: null,
      screenshotWidth: null,
      screenshotHeight: null,
      screenshotLatencyMs: null,
      snapshot: null,
      actionResult: addBatchConsoleErrors({
        success: false,
        totalLatencyMs,
        stepResults,
        observation: null
      }, session, consoleSeqStart),
      error: {
        code: "CANCELLED",
        message: CANCELLED_MESSAGE
      }
    };
  }

  // The batch may have navigated onto a restricted page (openURL, or a click on a store link). Chrome detached
  // the debugger there, so skip the CDP observation and frame capture and hand back the guidance instead.
  const finalTab = await getTabOrNull(tab.id);
  const finalRestriction = finalTab ? await tabRestrictionReason(finalTab) : null;
  if (finalRestriction) {
    const totalLatencyMs = Math.round((performance.now() - batchStart) * 100) / 100;
    return {
      type: "response",
      id: req.id,
      ok: true,
      tabId: tab.id,
      windowId: finalTab.windowId ?? null,
      profileName: state.profileName,
      url: finalTab.url || null,
      title: finalTab.title || null,
      restricted: true,
      screenshotBase64: null,
      screenshotWidth: null,
      screenshotHeight: null,
      screenshotLatencyMs: null,
      snapshot: null,
      actionResult: addBatchConsoleErrors({
        success: allSucceeded,
        totalLatencyMs,
        stepResults,
        observation: null,
        agentFeedback: restrictedPageFeedback(finalTab, finalRestriction)
      }, session, consoleSeqStart),
      error: null
    };
  }

  resetIdleTimer(tab.id);

  let observation = null;
  if (finalTab) {
    session.url = finalTab.url || session.url || "";
    session.title = finalTab.title || session.title || "";
  }
  let tabInfo = finalTab || tab;
  let screenshotBase64 = null;
  let screenshotWidth = null;
  let screenshotHeight = null;
  let screenshotLatencyMs = null;

  // Determine observationMode: "auto" is the default on browser_act when returnObservation is true.
  const effectiveActObsMode = !returnObservation
    ? "none"
    : (req.observationMode || (req.returnDiffOnly === true ? "delta" : "auto"));

  if (effectiveActObsMode !== "none") {
    const observed = await observeTab(tab.id, req.maxElements || 280, {
      observationMode: effectiveActObsMode,
      returnDiffOnly: req.returnDiffOnly === true,
      includeText: req.includeText !== false,
      includeTables: req.includeTables !== false,
      includeOffscreen: req.includeOffscreen === true,
      filter: req.filter || null,
      includeScreenshot: wantScreenshot,
      fullResolution: req.fullResolution === true,
      viewportWidth: req.viewportWidth,
      viewportHeight: req.viewportHeight,
      ...(typeof req.preferCdpAx === "boolean" ? { preferCdpAx: req.preferCdpAx } : {})
    });
    observation = observed.snapshot;
    tabInfo = observed.tab || tabInfo;
    if (observed.screenshotBase64) {
      screenshotBase64 = observed.screenshotBase64;
      screenshotWidth = observed.screenshotWidth;
      screenshotHeight = observed.screenshotHeight;
    } else {
      schedulePreviewFrame(tab.id);
    }
  } else if (wantScreenshot) {
    const shotStart = performance.now();
    try {
      const viewport = effectiveViewport(session);
      const pixelRatio = viewport.scale || 1;
      const fitBox = screenshotBox(req);
      const scrollEval = fitBox
        ? await sendCDP(tab.id, "Runtime.evaluate", {
            expression: "({ x: window.scrollX || 0, y: window.scrollY || 0 })",
            returnByValue: true
          }).catch(() => null)
        : null;
      const captureParams = buildScaledCaptureParams({
        quality: 82,
        fitBox,
        viewport,
        scroll: scrollEval?.result?.value || { x: 0, y: 0 }
      });
      const cap = await withTabIndicatorHidden(tab.id, () => sendCDP(tab.id, "Page.captureScreenshot", captureParams));
      if (cap?.data) {
        const clipScale = captureParams.clip?.scale ?? 1;
        let shot = jpegShot(cap.data, {
          width: Math.round((captureParams.clip ? captureParams.clip.width : viewport.width) * clipScale * pixelRatio),
          height: Math.round((captureParams.clip ? captureParams.clip.height : viewport.height) * clipScale * pixelRatio)
        });
        if (fitBox) {
          const fitted = sizeInBox(shot.width, shot.height, fitBox);
          if (shot.estimated || fitted.width !== shot.width || fitted.height !== shot.height) {
            const scaled = await fitJpegInBox(shot.data, fitBox, 82).catch(() => null);
            if (scaled) shot = scaled;
          }
        }
        screenshotBase64 = shot.data;
        screenshotWidth = shot.width;
        screenshotHeight = shot.height;
        screenshotLatencyMs = Math.round((performance.now() - shotStart) * 100) / 100;
        emitPreviewFrameData(tab.id, shot.data, { verifiedClean: true });
      }
    } catch (_) {}
  } else {
    schedulePreviewFrame(tab.id);
  }

  const totalLatencyMs = Math.round((performance.now() - batchStart) * 100) / 100;
  const networkErrors = collectBatchNetworkErrors(session, batchStartWallMs);
  const actionResult = {
    success: allSucceeded,
    totalLatencyMs,
    stepResults,
    observation
  };
  if (networkErrors) actionResult.networkErrors = networkErrors;
  addBatchConsoleErrors(actionResult, session, consoleSeqStart);

  return {
    type: "response",
    id: req.id,
    ok: true,
    tabId: tab.id,
    profileName: state.profileName,
    url: tabInfo?.url || session.url,
    title: tabInfo?.title || session.title,
    screenshotBase64,
    screenshotWidth,
    screenshotHeight,
    screenshotLatencyMs,
    snapshot: null,
    actionResult,
    error: null
  };
}

async function handleFocusTabCommand(req) {
  const tab = await resolveTargetTab(req.tabId);
  markSelfActivation(tab.id);
  const updated = await chrome.tabs.update(tab.id, { active: true, highlighted: true });
  const winId = updated?.windowId ?? tab.windowId;
  if (winId != null) {
    const updateInfo = { focused: true };
    try {
      const win = await chrome.windows.get(winId);
      if (win?.state === "minimized") {
        updateInfo.state = "normal";
      }
    } catch (_) {}
    await chrome.windows.update(winId, updateInfo);
  }
  return {
    type: "response",
    id: req.id,
    ok: true,
    tabId: tab.id,
    profileName: state.profileName,
    url: updated?.url || tab.url || null,
    title: updated?.title || tab.title || null,
    snapshot: null,
    actionResult: null,
    error: null
  };
}

async function handleStopStreamCommand(req) {
  const targetTabId = req.tabId ?? null;
  if (targetTabId != null) {
    await stopStreamingAndDetach(targetTabId, true);
  } else {
    const allIds = Array.from(state.tabSessions.keys());
    for (const id of allIds) {
      await stopStreamingAndDetach(id, true);
    }
  }
  return {
    type: "response",
    id: req.id,
    ok: true,
    tabId: targetTabId,
    profileName: state.profileName,
    url: null,
    title: null,
    snapshot: null,
    actionResult: null,
    error: null
  };
}

function sendCancelledResponse(req, tabId = null) {
  sendWS({
    type: "response",
    id: req.id,
    ok: false,
    tabId: tabId ?? req.tabId ?? state.lastTabId ?? null,
    profileName: state.profileName,
    url: null,
    title: null,
    snapshot: null,
    actionResult: null,
    error: {
      code: "CANCELLED",
      message: CANCELLED_MESSAGE
    }
  });
}

function dispatchDaemonRequest(req) {
  // Fire-and-forget from the daemon: it put the user's app back in front, so put back the tabs that came with it.
  // Again a moment later, for a tab change still settling (focus-guard.js).
  if (req.command === "focus_guard_restore") {
    void restoreFocusGuardTabs();
    setTimeout(() => void restoreFocusGuardTabs(), FOCUS_GUARD_SETTLE_MS * 2);
    return;
  }
  if (req.command === "reload_extension") {
    handleDaemonRequest(req);
    return;
  }
  if (req.command === "tabs" || req.command === "close_owned_tabs" || (req.command === "extract" && String(req.mode || "auto").trim().toLowerCase() === "downloads")) {
    handleDaemonRequest(req);
    return;
  }

  const reqGlobalGen = state.cancelGeneration;

  if (req.command === "open") {
    const reqTabGen = req.tabId != null ? getTabCancelGen(req.tabId) : null;
    const cancelToken = createCancelToken(req.tabId ?? null, reqGlobalGen, reqTabGen, req.id);
    // Do NOT wrap the full open lifecycle in state.openQueue; handleOpenCommand narrows openQueue strictly to tab acquisition!
    handleDaemonRequest(req, null, cancelToken);
    return;
  }

  if (req.command === "focus_tab") {
    handleDaemonRequest(req);
    return;
  }

  if (req.command === "stop_stream") {
    // A paused batch owns the tab's queue. Cancel its wait before queuing an explicit detach.
    for (const [id, session] of state.tabSessions) {
      if (req.tabId == null || req.tabId === id) cancelTabIndicatorUserPause(id, session.tabIndicator);
    }
    if (req.tabId != null) {
      const cancelToken = createCancelToken(req.tabId, reqGlobalGen);
      enqueueTabCommand(req.tabId, () => handleDaemonRequest(req, null, cancelToken));
    } else {
      const cancelToken = createCancelToken(null, reqGlobalGen, 0);
      enqueueOpenCommand(() => handleDaemonRequest(req, null, cancelToken));
    }
    return;
  }

  const reqTabGen = req.tabId != null ? getTabCancelGen(req.tabId) : null;

  (async () => {
    try {
      const tab = await resolveTargetTab(req.tabId);
      const cancelToken = createCancelToken(tab.id, reqGlobalGen, reqTabGen != null ? reqTabGen : getTabCancelGen(tab.id), req.id);
      if (isCancelled(tab.id, cancelToken)) {
        sendCancelledResponse(req, tab.id);
        return;
      }
      enqueueTabCommand(tab.id, () => handleDaemonRequest(req, tab, cancelToken));
    } catch (err) {
      sendWS({
        type: "response",
        id: req.id,
        ok: false,
        tabId: req.tabId ?? state.lastTabId ?? null,
        profileName: state.profileName,
        url: null,
        title: null,
        snapshot: null,
        actionResult: null,
        error: {
          code: err?.code || "EXTENSION_ERROR",
          message: err?.message || String(err)
        }
      });
    }
  })();
}

// Answers first, then reloads, so the daemon gets the answer before the socket closes. Chrome restarts the service
// worker with the code now in the extension's folder, which reconnects and pairs again on its own (the key is in
// chrome.storage.local). Debugger sessions end, and the list of tabs UseMac opened (chrome.storage.session) is lost.
function handleReloadExtensionCommand(req) {
  const startedAt = Date.now();
  const reloadWhenSent = () => {
    const pending = state.ws && state.ws.readyState === WebSocket.OPEN ? state.ws.bufferedAmount : 0;
    if (pending > 0 && Date.now() - startedAt < 1000) {
      setTimeout(reloadWhenSent, 50);
      return;
    }
    try {
      chrome.runtime.reload();
    } catch (_) {}
  };
  setTimeout(reloadWhenSent, 150);
  return {
    type: "response",
    id: req.id,
    ok: true,
    tabId: null,
    profileName: state.profileName,
    extensionVersion: EXTENSION_VERSION,
    url: null,
    title: null,
    snapshot: null,
    actionResult: null,
    error: null
  };
}

async function handleDaemonRequest(req, preResolvedTab = null, cancelToken = null) {
  await resolveProfileInfo();
  const targetTabId = preResolvedTab?.id ?? req.tabId ?? null;
  if (cancelToken && isCancelled(targetTabId, cancelToken)) {
    sendCancelledResponse(req, targetTabId);
    return;
  }
  let activitySession = null;
  const focusGuarded = (req.command === "open" || req.command === "act") && await armFocusGuard(req.id);
  try {
    const tabWork = ["act", "observe", "extract", "screenshot"].includes(req.command) && targetTabId != null
      && !(req.command === "extract" && String(req.mode || "auto").trim().toLowerCase() === "downloads");
    if (tabWork) {
      if (state.tabSessions.get(targetTabId)?.privateHandoff) throw CANCELLED_ERROR;
      state.userCancelledTabs.delete(targetTabId);
      activitySession = startTabActivity(targetTabId, req.id, req.agentName);
    }
    const startingSession = activitySession ?? state.tabSessions.get(targetTabId);
    const handoffEpoch = startingSession?.handoffEpoch ?? 0;
    let response;
    switch (req.command) {
      case "tabs":
        response = await handleTabsCommand(req);
        break;
      case "open":
        response = await handleOpenCommand(req, cancelToken);
        break;
      case "observe":
        response = await handleObserveCommand(req, preResolvedTab);
        break;
      case "extract":
        response = await handleExtractCommand(req, preResolvedTab);
        break;
      case "screenshot":
        response = await handleScreenshotCommand(req, preResolvedTab);
        break;
      case "act":
        response = await handleActCommand(req, preResolvedTab, cancelToken);
        break;
      case "focus_tab":
        response = await handleFocusTabCommand(req);
        break;
      case "stop_stream":
        response = await handleStopStreamCommand(req);
        break;
      case "close_owned_tabs":
        response = await enqueueOwnedTabIdsUpdate(() => handleCloseOwnedTabsCommand(req));
        break;
      case "reload_extension":
        response = handleReloadExtensionCommand(req);
        break;
      default:
        throw { code: "UNKNOWN_COMMAND", message: `Unknown command: ${req.command}` };
    }
    const afterSession = req.command === "open" ? state.tabSessions.get(response.tabId) : state.tabSessions.get(targetTabId);
    if ((tabWork || req.command === "open") &&
        (afterSession?.privateHandoff || (startingSession && startingSession.handoffEpoch !== handoffEpoch))) {
      throw CANCELLED_ERROR;
    }
    endTabActivity(activitySession, req.id);
    if (focusGuarded) disarmFocusGuard(req.id);
    sendWS(response);
  } catch (rawErr) {
    endTabActivity(activitySession, req.id);
    if (focusGuarded) disarmFocusGuard(req.id);
    let err = rawErr;
    try {
      err = await toRestrictedPageErrorIfNeeded(rawErr, targetTabId);
    } catch (_) {}
    sendWS({
      type: "response",
      id: req.id,
      ok: false,
      tabId: err?.tabId ?? req.tabId ?? preResolvedTab?.id ?? state.lastTabId ?? null,
      createdTab: err?.createdTab,
      profileName: state.profileName,
      url: null,
      title: null,
      snapshot: null,
      actionResult: null,
      error: {
        code: err?.code || "EXTENSION_ERROR",
        message: err?.message || String(err)
      }
    });
  }
}

chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  if (!message || typeof message !== "object") {
    return false;
  }

  if (message.type === "getState") {
    (async () => {
      try {
        await resolveProfileInfo();
        await loadPairingKey();
        if (!state.hasKey && state.authState !== "unpaired") {
          state.authState = "unpaired";
        }
        const attachedSessions = Array.from(state.tabSessions.values()).filter((s) => s.attached);
        const tabs = attachedSessions.map((s) => ({
          tabId: s.tabId,
          title: s.title || "",
          url: s.url || ""
        }));
        sendResponse({
          wsState: state.wsState,
          authState: state.authState,
          hasKey: state.hasKey,
          profileName: state.profileName,
          tabs,
          endpoint: bridgeEndpoint(state.connectedPort ?? BRIDGE_PORTS[0]),
          extensionStatus: state.authState === "ready" ? state.appExtensionStatus || null : null
        });
      } catch (_) {
        sendResponse({
          wsState: state.wsState,
          authState: state.authState,
          hasKey: state.hasKey,
          profileName: state.profileName,
          tabs: [],
          endpoint: bridgeEndpoint(state.connectedPort ?? BRIDGE_PORTS[0])
        });
      }
    })();
    return true;
  }

  if (message.type === "setProfileName") {
    const trimmed = String(message.profileName || "").trim();
    (async () => {
      try {
        if (trimmed) {
          await chrome.storage.local.set({ profileName: trimmed });
          state.profileName = trimmed;
          state.profileInitialized = true;
        } else {
          await chrome.storage.local.remove(["profileName"]);
          state.profileInitialized = false;
          await resolveProfileInfo(true);
        }
        if (state.authState === "ready") {
          await sendProfileInfo();
        }
        sendResponse({
          ok: true,
          profileName: state.profileName
        });
      } catch (err) {
        sendResponse({
          ok: false,
          error: err?.message || String(err),
          profileName: state.profileName
        });
      }
    })();
    return true;
  }

  if (message.type === "setPairingKey") {
    (async () => {
      try {
        const parsed = UsemacBridgeAuth.parsePairingKey(message.key);
        if (!parsed) {
          sendResponse({ ok: false, error: "invalid_format" });
          return;
        }
        const normalized = String(message.key).trim().toLowerCase();
        await chrome.storage.local.set({ bridgeKey: normalized });
        state.bridgeKeyBytes = parsed;
        state.hasKey = true;
        state.keyLoaded = true;
        state.authState = "authenticating";
        state.reconnectAttempts = 0;
        state.nextReconnectAllowedAt = 0;
        connectWS(true);
        sendResponse({ ok: true });
      } catch (err) {
        sendResponse({ ok: false, error: err?.message || String(err) });
      }
    })();
    return true;
  }

  if (message.type === "clearPairingKey") {
    (async () => {
      try {
        await chrome.storage.local.remove(["bridgeKey"]);
        state.bridgeKeyBytes = null;
        state.hasKey = false;
        state.keyLoaded = true;
        state.authState = "unpaired";
        state.reconnectAttempts = 0;
        state.nextReconnectAllowedAt = 0;
        connectWS(true);
        sendResponse({ ok: true });
      } catch (err) {
        sendResponse({ ok: false, error: err?.message || String(err) });
      }
    })();
    return true;
  }

  if (message.type === "releaseTab") {
    (async () => {
      try {
        if (typeof message.tabId === "number") {
          await handleCancel(message.tabId);
        }
        sendResponse({ ok: true });
      } catch (err) {
        sendResponse({ ok: false, error: err?.message || String(err) });
      }
    })();
    return true;
  }

  if (message.type === "stopAll") {
    (async () => {
      try {
        await handleCancel(null);
        sendResponse({ ok: true });
      } catch (err) {
        sendResponse({ ok: false, error: err?.message || String(err) });
      }
    })();
    return true;
  }

  if (message.type === "reconnect") {
    state.reconnectAttempts = 0;
    state.nextReconnectAllowedAt = 0;
    if (state.authState === "key_mismatch") {
      state.authState = state.hasKey ? "authenticating" : "unpaired";
    }
    connectWS(true);
    sendResponse({ ok: true, wsState: state.wsState, authState: state.authState });
    return false;
  }

  return false;
});
