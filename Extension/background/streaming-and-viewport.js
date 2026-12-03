// CDP sessions, viewport tracking, and live preview streaming.

async function sendCDP(tabId, method, params = {}, cdpSessionId = null) {
  const target = cdpSessionId ? { tabId, sessionId: cdpSessionId } : { tabId };
  if (method === "Page.captureScreenshot") {
    const session = state.tabSessions.get(tabId);
    if (session?.privateHandoff) throw CANCELLED_ERROR;
    const epoch = session?.handoffEpoch;
    const image = await chrome.debugger.sendCommand(target, method, params);
    if (state.tabSessions.get(tabId) !== session || session?.handoffEpoch !== epoch) throw CANCELLED_ERROR;
    return image;
  }
  const pointer = TAB_INDICATOR_POINTER_METHODS.has(method);
  if (pointer && !cdpSessionId) await tabIndicatorBeforeAgentPointer(tabId, method, params);
  const kind = pointer && !(method === "Input.dispatchMouseEvent" && params.type === "mouseMoved")
    ? "pointer"
    : tabIndicatorKeyboardMethods.has(method) ? "keyboard" : null;
  if (!kind) return chrome.debugger.sendCommand(target, method, params);
  const input = beginTabIndicatorAgentInput(tabId, kind);
  try {
    return await chrome.debugger.sendCommand(target, method, params);
  } finally {
    endTabIndicatorAgentInput(tabId, kind, input);
  }
}

const TAB_EMULATION_KEY = "usemacTabEmulation";
// UseMac never changes a tab's viewport or layout size (no Emulation.setDeviceMetricsOverride, for any tab or
// request): emulation only covers what leaves the layout alone, prefers-color-scheme and touch input.
const EMULATION_PRESETS = {
  reset: { reset: true, colorScheme: "system" }
};
const VIEWPORT_EMULATION_KEYS = ["width", "height", "scale", "deviceScaleFactor", "mobile"];
const VIEWPORT_LOCKED_MESSAGE =
  "UseMac never changes a tab's viewport size, so width, height, scale and device presets are not supported. " +
  "Screenshots are scaled or cropped instead; emulation only sets colorScheme and touch.";

function validateTabEmulation(raw) {
  const invalid = (message) => { throw { code: "INVALID_ARGUMENT", message }; };
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) invalid("emulation must be an object.");
  const name = (value) => typeof value === "string" ? value.trim().toLowerCase() : null;
  const preset = name(raw.preset);
  const scheme = name(raw.colorScheme);
  if (VIEWPORT_EMULATION_KEYS.some((key) => raw[key] != null) || ["mobile", "tablet", "desktop"].includes(preset)) {
    invalid(VIEWPORT_LOCKED_MESSAGE);
  }
  if (raw.preset != null && !Object.hasOwn(EMULATION_PRESETS, preset)) invalid("preset must be reset.");
  if (raw.colorScheme != null && !["dark", "light", "system"].includes(scheme)) {
    invalid("colorScheme must be dark, light, or system.");
  }
  if (raw.touch != null && typeof raw.touch !== "boolean") invalid("touch must be a boolean.");
  if (!preset && !scheme && raw.touch == null) invalid("emulation requires colorScheme, touch, or preset reset.");
  if (preset === "reset") {
    if (raw.touch != null || (scheme && scheme !== "system")) invalid("reset cannot be combined with emulation overrides.");
    return EMULATION_PRESETS.reset;
  }
  return { colorScheme: scheme || "system", ...(raw.touch != null ? { touch: raw.touch } : {}) };
}

// A spec stored by an older build may still carry viewport fields: they are dropped, never applied.
function layoutSafeEmulation(spec) {
  if (!spec || spec.reset) return spec;
  const { colorScheme, touch } = spec;
  return { colorScheme: colorScheme || "system", ...(touch != null ? { touch } : {}) };
}

// Each tab serializes its CDP changes; the shared storage map also needs a lock across different tab queues.
let emulationStoreQueue = Promise.resolve();
async function readTabEmulations() {
  return (await chrome.storage.session.get(TAB_EMULATION_KEY))?.[TAB_EMULATION_KEY] || {};
}

function changeEmulationStore(update) {
  const next = emulationStoreQueue.then(async () => {
    const entries = await readTabEmulations();
    if (update(entries)) await chrome.storage.session.set({ [TAB_EMULATION_KEY]: entries });
  });
  emulationStoreQueue = next.catch(() => {});
  return next;
}

function storeTabEmulation(tabId, entry) {
  return changeEmulationStore((entries) => {
    if (entry) {
      entries[tabId] = entry;
      return true;
    }
    return deleteEmulationEntry(entries, tabId);
  });
}

function deleteEmulationEntry(entries, tabId) {
  if (!Object.hasOwn(entries, tabId)) return false;
  delete entries[tabId];
  return true;
}

function serializeEmulation(session, change) {
  const next = session.emulationQueue.then(change);
  session.emulationQueue = next.catch(() => {});
  return next;
}

async function setEmulatedMediaAndTouch(tabId, spec, childSessionId = null) {
  const scheme = spec?.colorScheme;
  const features = scheme && scheme !== "system" ? [{ name: "prefers-color-scheme", value: scheme }] : [];
  const enabled = spec?.touch === true;
  await sendCDP(tabId, "Emulation.setEmulatedMedia", { features }, childSessionId);
  await sendCDP(tabId, "Emulation.setTouchEmulationEnabled", { enabled }, childSessionId);
  // Chromium has one mouse-to-touch emulator per tab; this command is top-target only.
  if (childSessionId) return;
  await sendCDP(tabId, "Emulation.setEmitTouchEventsForMouse", {
    enabled,
    ...(enabled ? { configuration: "mobile" } : {})
  }, childSessionId);
}

async function setTabEmulationOverrides(tabId, session, spec) {
  await setEmulatedMediaAndTouch(tabId, spec);
  for (const childId of [...session.childTargets.keys()]) {
    try {
      await setEmulatedMediaAndTouch(tabId, spec, childId);
    } catch (error) {
      // A disappearing target no longer has any overrides to update or roll back.
      if (session.childTargets.has(childId)) throw error;
    }
  }
}

function applyTabEmulation(tabId, session, rawEmulation, { restored = null, allowUnpersistedOwner = false } = {}) {
  const validated = restored?.spec ? layoutSafeEmulation(restored.spec) : validateTabEmulation(rawEmulation);
  const spec = validated.reset ? null : validated;
  return serializeEmulation(session, async () => {
    if (!session.attached || session.privateHandoff || state.userCancelledTabs.has(tabId)) throw CANCELLED_ERROR;
    if (!allowUnpersistedOwner) await assertEmulationTabOwned(tabId);
    const handoffEpoch = session.handoffEpoch;
    const attached = () =>
      session.attached && !state.userCancelledTabs.has(tabId) && state.tabSessions.get(tabId) === session;
    const assertCurrent = () => {
      if (!attached() || session.privateHandoff || session.handoffEpoch !== handoffEpoch) throw CANCELLED_ERROR;
    };
    const previous = session.emulation;
    const previousGeneration = session.emulationGeneration;
    const generation = restored?.generation ?? previousGeneration + 1;
    let beganCDP = false;
    let saved = false;
    try {
      assertCurrent();
      beganCDP = true;
      await setTabEmulationOverrides(tabId, session, spec);
      assertCurrent();
      if (!restored) {
        await storeTabEmulation(tabId, spec ? { spec, generation } : null);
        saved = true;
      }
      assertCurrent();
    } catch (error) {
      if (beganCDP && attached()) {
        try {
          if (saved) {
            await storeTabEmulation(tabId, previous ? { spec: previous, generation: previousGeneration } : null);
          }
          if (attached()) await setTabEmulationOverrides(tabId, session, previous);
        } catch (_) {
          // Detaching clears the debugger's overrides if CDP can't restore them directly.
          await stopStreamingAndDetach(tabId, true, "detached");
        }
      }
      throw error;
    }
    session.emulation = spec;
    session.emulationGeneration = generation;
    session.liveViewport = null;
    await refreshLiveViewport(tabId, session);
  });
}

function clearEndedTabEmulations(keep) {
  const tracked = new Set([...state.tabSessions.keys(), ...state.tabQueues.keys()]);
  const clearDetached = changeEmulationStore((entries) => {
    const detached = Object.keys(entries).filter((id) => !tracked.has(Number(id)) && !keep.has(Number(id)));
    for (const id of detached) delete entries[id];
    return detached.length > 0;
  });
  const clearTracked = [...tracked].filter((tabId) => !keep.has(tabId)).map((tabId) =>
    enqueueTabCommand(tabId, async () => {
      const session = state.tabSessions.get(tabId);
      if (session?.attached && session.emulation) {
        try {
          await applyTabEmulation(tabId, session, { preset: "reset" });
        } catch (_) {
          await stopStreamingAndDetach(tabId, true, "detached");
          await storeTabEmulation(tabId, null);
        }
      } else {
        await storeTabEmulation(tabId, null);
      }
    }, { countsAsActivity: false })
  );
  return Promise.allSettled([clearDetached, ...clearTracked]);
}

const consoleEncoder = new TextEncoder();

function boundedConsoleString(value, limit) {
  return typeof value === "string" ? value.slice(0, limit) : "";
}

function formatConsoleRemoteObject(remote) {
  if (!remote) return "";
  const primitive = remote.value;
  if (primitive === null || ["string", "number", "boolean"].includes(typeof primitive)) {
    return String(primitive).slice(0, 500);
  }
  const label = boundedConsoleString(remote.unserializableValue || remote.description || remote.className || remote.type, 500);
  const properties = remote.preview?.properties;
  if (!Array.isArray(properties) || !properties.length) return label;
  const preview = properties.slice(0, 5).map((property) =>
    `${boundedConsoleString(property.name, 60)}: ${boundedConsoleString(property.value || property.type, 80)}`
  ).join(", ");
  return `${label} {${preview}}`.slice(0, 500);
}

function normalizeConsoleLevel(level) {
  if (["error", "assert", "exception"].includes(level)) return "error";
  if (level === "warn" || level === "warning") return "warn";
  if (level === "debug" || level === "verbose") return "debug";
  return level === "info" ? "info" : "log";
}

function captureConsoleEvent(session, childSessionId, method, params) {
  if (session.privateHandoff || params?.entry?.source === "network") return;
  const capturedAt = params?.timestamp ?? params?.entry?.timestamp;
  if (Number.isFinite(capturedAt) && capturedAt < session.handoffEndedAt) return;
  const child = childSessionId ? session.childTargets.get(childSessionId) : null;
  if (childSessionId && !child) return;
  const now = Date.now();
  while (session.consoleWindowEvents && now - session.consoleWindowStartMs >= CONSOLE_FLOOD_WINDOW_MS) {
    session.consoleWindowBytes -= session.consoleWindow.shift().bytes;
    session.consoleWindowEvents -= 1;
    session.consoleWindowStartMs = session.consoleWindow[0]?.at || 0;
  }
  if (session.consoleWindowEvents >= CONSOLE_FLOOD_MAX_EVENTS || session.consoleWindowBytes >= CONSOLE_FLOOD_MAX_BYTES) {
    session.consoleDroppedCount += 1;
    return;
  }
  const exception = method === "Runtime.exceptionThrown" ? params?.exceptionDetails : null;
  const log = method === "Log.entryAdded" ? params?.entry : null;
  const rawLevel = exception ? "exception" : log ? log.level : params?.type;
  const source = exception ? "exception" : log ? "log" : `console.${boundedConsoleString(rawLevel, 24) || "log"}`;
  const level = normalizeConsoleLevel(rawLevel);
  let text = "";
  if (exception || log) {
    text = boundedConsoleString(exception?.exception?.description || exception?.text || log?.text, 500);
  } else {
    const args = params?.args;
    for (const arg of Array.isArray(args) ? args.slice(0, 12) : []) {
      if (text) text += " ";
      text += formatConsoleRemoteObject(arg);
      if (text.length >= 500) break;
    }
  }
  text = text.slice(0, 500);
  const details = exception || log || params;
  const frames = details?.stackTrace?.callFrames?.slice(0, 3) || [];
  const first = frames[0];
  const url = boundedConsoleString(details?.url || first?.url, 240);
  let frameOrigin = "";
  try {
    const origin = new URL(child ? child.url : session.url).origin;
    if (origin !== "null") frameOrigin = origin.slice(0, 240);
  } catch (_) {}
  const entry = {
    seq: session.consoleSeq + 1, level, source, text, url,
    line: details?.lineNumber ?? first?.lineNumber ?? null,
    column: details?.columnNumber ?? first?.columnNumber ?? null,
    stack: frames.map((frame) =>
      `${boundedConsoleString(frame.functionName, 80) || "(anonymous)"} @ ${boundedConsoleString(frame.url, 240)}:${frame.lineNumber ?? 0}:${frame.columnNumber ?? 0}`
    ).join("\n") || null,
    timestampMs: now, tabId: session.tabId, documentId: session.documentId, frameOrigin, isOOPIF: Boolean(child)
  };
  const bytes = consoleEncoder.encode(JSON.stringify(entry)).length;
  session.consoleWindow.push({ at: now, bytes });
  session.consoleWindowStartMs = session.consoleWindow[0].at;
  session.consoleWindowEvents += 1;
  session.consoleWindowBytes += bytes;
  if (session.consoleWindowBytes > CONSOLE_FLOOD_MAX_BYTES) {
    session.consoleDroppedCount += 1;
    return;
  }
  const normalized = (value) => value.replace(/\s+/g, " ").trim();
  const normalizedText = normalized(text);
  const recent = level === "error" ? session.consoleErrors : session.consoleRing;
  const duplicate = recent.findLast((item) =>
    now - item.timestampMs < CONSOLE_FLOOD_WINDOW_MS && item.level === level
    && item.documentId === entry.documentId && item.frameOrigin === frameOrigin && item.isOOPIF === entry.isOOPIF
    && normalized(item.text) === normalizedText
  );
  if (duplicate) {
    session.consoleRepeatedCount += 1;
    return;
  }
  session.consoleSeq = entry.seq;
  session.consoleRing.push(entry);
  if (session.consoleRing.length > CONSOLE_RING_MAX) session.consoleRing.shift();
  if (level === "error") {
    session.consoleErrors.push(entry);
    if (session.consoleErrors.length > CONSOLE_ERRORS_MAX) session.consoleErrors.shift();
  }
}

function clearCapturedConsole(session) {
  session.consoleRing = [];
  session.consoleErrors = [];
  session.consoleDroppedCount = 0;
  session.consoleRepeatedCount = 0;
  // Keep the flood budget across navigations and handoffs so neither resets the rate limit.
}

async function initChildTargetSession(tabId, childSessionId) {
  const session = state.tabSessions.get(tabId);
  if (!session || !session.attached) return;
  const entry = session.childTargets.get(childSessionId);
  if (!entry) return;
  await Promise.all([
    sendCDP(tabId, "Runtime.enable", {}, childSessionId).catch(() => {}),
    sendCDP(tabId, "Log.enable", {}, childSessionId).catch(() => {}),
    sendCDP(tabId, "DOM.enable", {}, childSessionId).catch(() => {}),
    sendCDP(tabId, "Page.enable", {}, childSessionId).catch(() => {}),
    sendCDP(tabId, "Network.enable", { maxPostDataSize: 0 }, childSessionId).catch(() => {}),
    sendCDP(tabId, "Target.setAutoAttach", {
      autoAttach: true,
      waitForDebuggerOnStart: false,
      flatten: true
    }, childSessionId).catch(() => {})
  ]);
  await serializeEmulation(session, async () => {
    if (session.emulation && session.childTargets.get(childSessionId) === entry) {
      await setEmulatedMediaAndTouch(tabId, session.emulation, childSessionId);
    }
  }).catch(() => {});
  entry.ready = true;
}

function pruneChildTarget(session, childSessionId) {
  if (!session || !childSessionId) return;
  const toDelete = [childSessionId];
  for (let i = 0; i < toDelete.length; i++) {
    const sid = toDelete[i];
    session.childTargets.delete(sid);
    for (const [otherSid, info] of session.childTargets.entries()) {
      if (info.parentSessionId === sid && !toDelete.includes(otherSid)) {
        toDelete.push(otherSid);
      }
    }
    const prefix = `${sid}:`;
    for (const ctxKey of Array.from(session.executionContexts.keys())) {
      if (ctxKey.startsWith(prefix)) {
        session.executionContexts.delete(ctxKey);
      }
    }
  }
}

function clearSessionFrameState(session) {
  if (!session) return;
  session.childTargets?.clear();
  session.executionContexts?.clear();
  session.elementFrameMap?.clear();
  session.frameSlots?.clear();
  session.nextFrameSlot = 1;
  session.lastChildFrames = [];
  session.lastSnapshot = null;
  session.networkPending?.clear();
  session.networkRing = [];
  session.networkErrors = [];
  clearCapturedConsole(session);
  session.documentId = (session.documentId || 0) + 1;
  session.topLoaderId = null;
  session.navigating = false;
  if (session.previewDebounceTimer) {
    clearTimeout(session.previewDebounceTimer);
    session.previewDebounceTimer = null;
  }
}

async function refreshTabMeta(tabId) {
  const session = state.tabSessions.get(tabId);
  try {
    const tab = await chrome.tabs.get(tabId);
    if (session) {
      session.url = tab.url || session.url || "";
      session.title = tab.title || session.title || "";
    }
    return tab;
  } catch (_) {
    return null;
  }
}

function clearIdleTimer(session) {
  if (session?.idleTimer) {
    clearTimeout(session.idleTimer);
    session.idleTimer = null;
  }
}

function resetIdleTimer(tabId, { markControlled = true } = {}) {
  const session = state.tabSessions.get(tabId);
  if (!session) return;
  clearIdleTimer(session);
  if (session.privateHandoff || state.recorder?.tabId === tabId) return;
  if (markControlled) markTabControlled(tabId);
  session.lastActiveAt = Date.now();
  session.idleTimer = setTimeout(() => {
    session.idleTimer = null;
    enqueueTabCommand(tabId, () => {
      if (!session.privateHandoff && state.recorder?.tabId !== tabId) return stopStreamingAndDetach(tabId, true, "idle");
    });
  }, IDLE_TIMEOUT_MS);
}

function stopCapturePump(session) {
  if (session?.capturePumpTimer) {
    clearInterval(session.capturePumpTimer);
    session.capturePumpTimer = null;
  }
}

// A tab queue runs one operation at a time. The request ID also identifies its frames and cursor.
function startTabActivity(tabId, requestId, agentName) {
  const session = getOrCreateTabSession(tabId);
  session.agentName = typeof agentName === "string" ? agentName.trim().slice(0, 80) : "";
  session.activity = { requestId, startedAt: Date.now(), blocked: false, socket: state.ws };
  sendWS({ type: "tab_activity", tabId, requestId, state: "started" });
  if (session.streaming) schedulePreviewFrame(tabId);
  scheduleTabIndicatorRender(tabId);
  return session;
}

function endTabActivity(session, requestId) {
  const activity = session?.activity;
  if (!activity || activity.requestId !== requestId) return;
  session.activity = null;
  if (state.ws === activity.socket) {
    sendWS({ type: "tab_activity", tabId: session.tabId, requestId, state: "ended" });
  }
  scheduleTabIndicatorRender(session.tabId);
}

function setTabActivityBlocked(tabId, blocked) {
  const activity = state.tabSessions.get(tabId)?.activity;
  if (!activity || activity.socket !== state.ws || activity.blocked === blocked) return;
  activity.blocked = blocked;
  sendWS({ type: "tab_activity", tabId, requestId: activity.requestId, state: blocked ? "blocked" : "resumed" });
  scheduleTabIndicatorRender(tabId);
}

function emitPreviewFrameData(tabId, jpegBase64, {
  verifiedClean = false,
  indicator = undefined,
  activity = state.tabSessions.get(tabId)?.activity
} = {}) {
  const session = state.tabSessions.get(tabId);
  if (!session || session.privateHandoff || !jpegBase64) return;
  const showsIndicator = verifiedClean ? false : (indicator !== undefined ? indicator : tabIndicatorFrameFlag(tabId));
  session.lastFrameAt = Date.now();
  const viewport = effectiveViewport(session);
  sendWS({
    type: "frame",
    tabId,
    requestId: activity && activity === session.activity && activity.socket === state.ws ? activity.requestId : undefined,
    profileName: state.profileName,
    url: session.url,
    title: session.title,
    viewportWidth: viewport.width,
    viewportHeight: viewport.height,
    jpegBase64,
    ...(showsIndicator !== undefined ? { indicator: showsIndicator } : {})
  });
}

async function captureAndEmitFrame(tabId) {
  const session = state.tabSessions.get(tabId);
  if (!session || !session.attached || session.privateHandoff || session.captureInFlight) {
    return;
  }
  const handoffEpoch = session.handoffEpoch;
  const documentId = session.documentId;
  const activity = session.activity;
  const indicatorBefore = Boolean(tabIndicatorFrameFlag(tabId));
  session.captureInFlight = true;
  session.lastPreviewCaptureAt = Date.now();
  try {
    // Never hide the tab indicator for live preview frames: hiding it causes visible blinking in Chrome.
    // Instead, tag frames that may contain the indicator so agent vision/diff never reuses them.
    const res = await sendCDP(tabId, "Page.captureScreenshot", {
      format: "jpeg",
      quality: 74,
      optimizeForSpeed: true
    });
    if (res?.data) {
      if (!session.url && !session.title) {
        await refreshTabMeta(tabId);
      }
      if (state.tabSessions.get(tabId) === session && session.handoffEpoch === handoffEpoch &&
          session.documentId === documentId) {
        const showsIndicator = indicatorBefore || Boolean(tabIndicatorFrameFlag(tabId));
        emitPreviewFrameData(tabId, res.data, {
          verifiedClean: !showsIndicator,
          indicator: showsIndicator ? true : false,
          activity: activity ?? null
        });
      }
    }
  } catch (_) {
    // Tab may have navigated or detached
  } finally {
    session.captureInFlight = false;
    if (state.tabSessions.get(tabId) === session && session.activity && session.activity !== activity) {
      schedulePreviewFrame(tabId);
    }
  }
}

function schedulePreviewFrame(tabId) {
  const session = state.tabSessions.get(tabId);
  if (!session?.attached || session.privateHandoff) return;
  if (session.previewDebounceTimer) {
    clearTimeout(session.previewDebounceTimer);
  }
  session.previewDebounceTimer = setTimeout(() => {
    session.previewDebounceTimer = null;
    captureAndEmitFrame(tabId).catch(() => {});
  }, PREVIEW_DEBOUNCE_MS);
}

function startCapturePump(tabId) {
  const session = getOrCreateTabSession(tabId);
  stopCapturePump(session);
  session.capturePumpTimer = setInterval(() => {
    // A tab the user can see gets its frames from the screencast; polling screenshots there forces repaints.
    // A covered window's tab is the exception (see checkCoveredWhileVisible).
    const onScreen = session.visibleToUser && !session.coveredWhileVisible;
    const controlled = session.tabIndicator ? (session.tabIndicator.controlled || session.tabIndicator.recording) : true;
    if (!session.streaming || !session.attached || session.captureInFlight || onScreen || !controlled) {
      return;
    }
    if (Date.now() - session.lastFrameAt > CAPTURE_STALE_MS) {
      captureAndEmitFrame(tabId);
    }
  }, CAPTURE_INTERVAL_MS);
}

function clearPendingFileChooser(session, value = null) {
  if (session?.pendingFileChooser) {
    const pending = session.pendingFileChooser;
    session.pendingFileChooser = null;
    if (pending.timer) clearTimeout(pending.timer);
    pending.resolve(value);
  }
}

function waitForFileChooser(tabId, timeoutMs = 2600) {
  const session = getOrCreateTabSession(tabId);
  clearPendingFileChooser(session, null);
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      if (session.pendingFileChooser?.timer === timer) {
        session.pendingFileChooser = null;
      }
      resolve(null);
    }, timeoutMs);
    session.pendingFileChooser = { resolve, timer };
  });
}

// `reason` tells the UseMac preview whether the tab is gone ("closed", "stopped", "detached") or only stopped
// streaming while it stays open ("idle", "evicted"), in which case its card is kept with the last frame.
async function stopStreamingAndDetach(tabId, emitStopped = true, reason = "stopped") {
  if (tabId == null) {
    const allIds = Array.from(state.tabSessions.keys());
    for (const id of allIds) {
      await stopStreamingAndDetach(id, emitStopped, reason);
    }
    return;
  }

  const session = state.tabSessions.get(tabId);
  if (!session) return;

  await revokeRecorder(tabId, reason, { resetIdle: false });
  await tabIndicatorBeforeDetach(tabId, session);
  clearIdleTimer(session);
  stopCapturePump(session);
  clearPendingFileChooser(session, null);
  clearSessionFrameState(session);
  const wasStreamingOrAttached = session.streaming || session.attached;
  session.streaming = false;
  session.attached = false;

  try {
    await sendCDP(tabId, "Page.stopScreencast");
  } catch (_) {}
  try {
    await chrome.debugger.detach({ tabId });
  } catch (_) {}

  state.tabSessions.delete(tabId);
  if (state.lastTabId === tabId) {
    const remaining = Array.from(state.tabSessions.keys());
    state.lastTabId = remaining.length > 0 ? remaining[remaining.length - 1] : null;
  }
  if (emitStopped && wasStreamingOrAttached) {
    sendWS({ type: "stream_stopped", tabId, reason });
  }
}

async function evictOldestSessionIfNeeded(keepingTabId) {
  const attached = Array.from(state.tabSessions.values())
    .filter((s) => s.attached && !s.privateHandoff && s.tabId !== state.recorder?.tabId && s.tabId !== keepingTabId)
    .sort((a, b) => Number(!!a.activity) - Number(!!b.activity) || a.lastActiveAt - b.lastActiveAt);

  while (attached.length >= MAX_CONCURRENT_ATTACHED_TABS) {
    const oldest = attached.shift();
    if (oldest) {
      await stopStreamingAndDetach(oldest.tabId, true, "evicted");
    }
  }
}

// --- Visible vs hidden tabs ---------------------------------------------------------------------------------------
// Coordinates use the measured layout. Visibility only decides
// where preview frames come from. A hidden tab gets a
// screenshot pump that keeps the preview fresh. A tab the user is looking at gets no pump (polling screenshots there
// forces repaints, which flicker); its preview comes from the screencast.

// CSS-pixel size and pixel ratio the page lays out into, as last measured. Until a measurement works this is
// FALLBACK_VIEWPORT_WIDTH x FALLBACK_VIEWPORT_HEIGHT, which is only reported, never applied.
function effectiveViewport(session) {
  return session?.liveViewport || { width: FALLBACK_VIEWPORT_WIDTH, height: FALLBACK_VIEWPORT_HEIGHT, scale: 1 };
}

// The user can see a tab when it is the active tab of a window that is not minimized. A failed lookup counts as
// hidden, which keeps the pump.
async function isTabVisibleToUser(tabId, knownTab = null) {
  try {
    const tab = knownTab || await chrome.tabs.get(tabId);
    if (!tab?.active) return false;
    const win = await chrome.windows.get(tab.windowId);
    return Boolean(win) && win.state !== "minimized";
  } catch (_) {
    return false;
  }
}

// Measures the page's real size into session.liveViewport. A tab Chrome has not laid out yet can report 0x0 (or
// close to it): then the tab's size in Chrome is used instead, and if that is not known either the last
// measurement stays.
async function refreshLiveViewport(tabId, session, knownTab = null) {
  const [evalRes, zoomVal] = await Promise.all([
    sendCDP(tabId, "Runtime.evaluate", {
      expression: "({ width: window.innerWidth, height: window.innerHeight, scale: window.devicePixelRatio })",
      returnByValue: true
    }).catch(() => null),
    chrome.tabs.getZoom(tabId).catch(() => 1)
  ]);
  const measured = evalRes?.result?.value || null;
  // The page zoom turns window pixels into CSS pixels (at 90%, a 1512 px window lays out 1680 px wide).
  const z = Number(zoomVal);
  const zoom = z > 0 ? z : 1;
  let width = Number(measured?.width) || 0;
  let height = Number(measured?.height) || 0;
  const scale = Number(measured?.scale) > 0 ? Number(measured.scale) : session.liveViewport?.scale || 1;
  if (width < MIN_USABLE_VIEWPORT || height < MIN_USABLE_VIEWPORT) {
    let tab = knownTab;
    if (!tab || !(Number(tab.width) > 0) || !(Number(tab.height) > 0)) {
      try {
        tab = await chrome.tabs.get(tabId);
      } catch (_) {}
    }
    width = Number(tab?.width) / zoom || 0;
    height = Number(tab?.height) / zoom || 0;
    if (width < MIN_USABLE_VIEWPORT || height < MIN_USABLE_VIEWPORT) return;
  }
  session.liveViewport = { width: Math.round(width), height: Math.round(height), scale, zoom };
}

// Puts an attached tab's capture pump in line with session.visibleToUser and control state.
function applyCapturePump(tabId, session) {
  const controlled = session.tabIndicator ? (session.tabIndicator.controlled || session.tabIndicator.recording) : true;
  const onScreen = session.visibleToUser && !session.coveredWhileVisible;
  if (onScreen || !controlled) {
    stopCapturePump(session);
  } else if (session.streaming && !session.capturePumpTimer) {
    startCapturePump(tabId);
  }
}

// Re-checks one attached tab and switches its pump when the user started or stopped seeing it. `remeasure` also
// refreshes its size (window resize, or a page with another zoom level).
async function syncTabVisibility(tabId, { remeasure = false } = {}) {
  const session = state.tabSessions.get(tabId);
  if (!session?.attached) return;
  const visible = await isTabVisibleToUser(tabId);
  if (state.tabSessions.get(tabId) !== session || !session.attached) return;
  const changed = visible !== session.visibleToUser;
  session.visibleToUser = visible;
  if (changed || remeasure) await refreshLiveViewport(tabId, session);
  if (!changed) return;
  applyCapturePump(tabId, session);
  if (visible && session.streaming) {
    // One fresh frame, so the preview does not wait for the screencast's next one.
    await captureAndEmitFrame(tabId);
  }
}

// Runs in the tab's command queue, so a running command never sees the measured size change halfway. Repeated
// events before it runs collapse into one check.
function scheduleVisibilitySync(tabId, { remeasure = false } = {}) {
  const session = state.tabSessions.get(tabId);
  if (!session?.attached) return;
  session.visibilitySyncRemeasure = session.visibilitySyncRemeasure || remeasure;
  if (session.visibilitySyncQueued) return;
  session.visibilitySyncQueued = true;
  enqueueTabCommand(tabId, async () => {
    session.visibilitySyncQueued = false;
    const remeasureNow = session.visibilitySyncRemeasure;
    session.visibilitySyncRemeasure = false;
    await syncTabVisibility(tabId, { remeasure: remeasureNow });
  }, { countsAsActivity: false }).catch(() => {});
}

function scheduleVisibilitySyncForAttachedTabs(options) {
  for (const [tabId, session] of state.tabSessions) {
    if (session.attached) scheduleVisibilitySync(tabId, options);
  }
}

// --- Covered windows ----------------------------------------------------------------------------------------------
// isTabVisibleToUser cannot tell a window covered by other windows (or on another Space) from one on screen, and
// Chrome stops painting a page it knows is occluded, so its screencast goes quiet and the preview froze until the
// next command. A quiet screencast alone proves nothing (a static page sends no frames either, and polling a tab
// on screen flickers), so when frames stop the watch asks the page: document.visibilityState is "hidden" only when
// Chrome is not showing it. Then the tab goes back to screenshot polling, at its real size like every tab, until
// the page reports "visible" again.
const SCREENCAST_STALL_MS = 1000;
const COVER_CHECK_INTERVAL_MS = CAPTURE_INTERVAL_MS;
const COVER_PROBE_INTERVAL_MS = 1000;

function startScreencastStallWatch(tabId) {
  const session = state.tabSessions.get(tabId);
  if (!session || session.stallWatchTimer) return;
  session.stallWatchTimer = setInterval(() => {
    if (state.tabSessions.get(tabId) !== session || !session.attached || !session.streaming) {
      clearInterval(session.stallWatchTimer);
      session.stallWatchTimer = null;
      session.coveredWhileVisible = false;
      return;
    }
    checkCoveredWhileVisible(tabId, session).catch(() => {});
  }, COVER_CHECK_INTERVAL_MS);
}

async function probePageHidden(tabId) {
  try {
    const res = await sendCDP(tabId, "Runtime.evaluate", {
      expression: "document.visibilityState",
      returnByValue: true
    });
    const value = res?.result?.value;
    return value === "hidden" ? true : value === "visible" ? false : null;
  } catch (_) {
    return null;
  }
}

async function checkCoveredWhileVisible(tabId, session) {
  if (!session.visibleToUser) {
    // Hidden tabs already poll (applyCapturePump); the cover state starts over when the tab is shown again.
    session.coveredWhileVisible = false;
    return;
  }
  const controlled = session.tabIndicator ? (session.tabIndicator.controlled || session.tabIndicator.recording) : true;
  if (!controlled) {
    stopCapturePump(session);
    return;
  }
  if (session.coverProbeInFlight) return;
  const now = Date.now();
  const lastScreencastFrameAt = session.lastScreencastFrameAt || 0;
  if (session.coveredWhileVisible) {
    if (!session.capturePumpTimer) startCapturePump(tabId);
    // Re-check about once a second, and at once when the screencast speaks again (the window may be back on top).
    const frameSinceProbe = lastScreencastFrameAt > (session.coverProbeAt || 0);
    if (!frameSinceProbe && now - (session.coverProbeAt || 0) < COVER_PROBE_INTERVAL_MS) return;
  } else {
    if (now - lastScreencastFrameAt < SCREENCAST_STALL_MS) return;
    if (now - (session.coverProbeAt || 0) < COVER_PROBE_INTERVAL_MS) return;
  }
  session.coverProbeInFlight = true;
  session.coverProbeAt = now;
  let hidden;
  try {
    hidden = await probePageHidden(tabId);
  } finally {
    session.coverProbeInFlight = false;
  }
  if (state.tabSessions.get(tabId) !== session || !session.attached || !session.streaming || !session.visibleToUser) {
    return;
  }
  if (hidden === true && !session.coveredWhileVisible) {
    session.coveredWhileVisible = true;
    const controlled = session.tabIndicator ? (session.tabIndicator.controlled || session.tabIndicator.recording) : true;
    if (controlled) {
      startCapturePump(tabId);
      await captureAndEmitFrame(tabId);
    }
  } else if (hidden === false && session.coveredWhileVisible) {
    session.coveredWhileVisible = false;
    stopCapturePump(session);
  }
}

async function ensureAttached(tabId) {
  if (state.userCancelledTabs.has(tabId)) throw CANCELLED_ERROR;
  const existing = state.tabSessions.get(tabId);
  if (existing?.attached) {
    existing.lastActiveAt = Date.now();
    state.lastTabId = tabId;
    return;
  }

  // Fail fast (before evicting other sessions) on pages Chrome will refuse to attach to.
  const tab = await assertTabScriptable(tabId);

  const session = getOrCreateTabSession(tabId);
  session.lastActiveAt = Date.now();
  state.lastTabId = tabId;

  await evictOldestSessionIfNeeded(tabId);
  if (state.userCancelledTabs.has(tabId)) throw CANCELLED_ERROR;

  try {
    await chrome.debugger.attach({ tabId }, "1.3");
  } catch (err) {
    throw await toRestrictedPageErrorIfNeeded(err, tabId);
  }
  if (state.tabSessions.get(tabId) !== session || state.userCancelledTabs.has(tabId)) throw CANCELLED_ERROR;
  session.attached = true;
  if (tab) {
    session.url = tab.url || session.url || "";
    session.title = tab.title || session.title || "";
  }

  // Parallel cold attach: enable all CDP domains + focus emulation + auto-attach + viewport/visibility in one wave.
  const [, , , , , , frameTreeRes, visible] = await Promise.all([
    sendCDP(tabId, "Page.enable"),
    sendCDP(tabId, "Runtime.enable"),
    sendCDP(tabId, "DOM.enable"),
    sendCDP(tabId, "Network.enable", { maxPostDataSize: 0 }).catch(() => {}),
    sendCDP(tabId, "Target.setAutoAttach", {
      autoAttach: true,
      waitForDebuggerOnStart: false,
      flatten: true
    }).catch(() => {}),
    sendCDP(tabId, "Emulation.setFocusEmulationEnabled", { enabled: true }).catch(() => {}),
    sendCDP(tabId, "Page.getFrameTree").catch(() => null),
    isTabVisibleToUser(tabId, tab),
    refreshLiveViewport(tabId, session, tab),
    sendCDP(tabId, "Log.enable").catch(() => {})
  ]);

  if (state.userCancelledTabs.has(tabId)) throw CANCELLED_ERROR;
  session.topLoaderId ||= frameTreeRes?.frameTree?.frame?.loaderId || null;
  await emulationStoreQueue;
  const desired = (await readTabEmulations().catch(() => ({})))[tabId];
  if (desired && (await loadOwnedTabIds()).has(tabId)) {
    try {
      await applyTabEmulation(tabId, session, null, { restored: desired });
    } catch (error) {
      await stopStreamingAndDetach(tabId, false);
      throw error;
    }
  }
  session.visibleToUser = visible;
  // Wait briefly for OOPIF Target.attachedToTarget events ONLY when Page.getFrameTree actually reports child frames.
  if (Array.isArray(frameTreeRes?.frameTree?.childFrames) && frameTreeRes.frameTree.childFrames.length > 0) {
    await sleep(25);
  }
}

async function ensureStreaming(tabId) {
  await ensureAttached(tabId);
  const session = getOrCreateTabSession(tabId);
  if (!session.streaming) {
    session.streaming = true;
    session.lastFrameAt = 0;
    try {
      await sendCDP(tabId, "Page.startScreencast", {
        format: "jpeg",
        quality: 76,
        maxWidth: 960,
        maxHeight: 600,
        everyNthFrame: 1
      });
    } catch (_) {}
    if (!session.visibleToUser) {
      startCapturePump(tabId);
    }
    startScreencastStallWatch(tabId);
    // Non-blocking initial preview frame so observe/act never stalls waiting on a preview JPEG.
    captureAndEmitFrame(tabId).catch(() => {});
  }
  resetIdleTimer(tabId);
}

chrome.debugger.onEvent.addListener((source, method, params) => {
  if (!source || source.tabId == null) {
    return;
  }
  if (method === "Page.downloadWillBegin") {
    if (state.tabSessions.get(source.tabId)?.privateHandoff) return;
    const at = Date.now();
    prunePageDownloads(at);
    state.pendingPageDownloads.push({
      tabId: source.tabId,
      url: params?.url || "",
      suggestedFilename: params?.suggestedFilename || "",
      at
    });
    if (state.pendingPageDownloads.length > PAGE_DOWNLOAD_MAX) state.pendingPageDownloads.shift();
    return;
  }
  const session = state.tabSessions.get(source.tabId);
  if (!session || !session.attached) {
    return;
  }
  if (method === "Runtime.consoleAPICalled" || method === "Runtime.exceptionThrown" || method === "Log.entryAdded") {
    captureConsoleEvent(session, source.sessionId, method, params);
    return;
  }
  if (method === "Runtime.bindingCalled" && params?.name === RECORDER_BINDING) {
    handleRecorderBinding(source, session, params);
    return;
  }
  observeRecorderLifecycle(source, session, method, params);
  if (method === "Page.javascriptDialogOpening") {
    if (session.privateHandoff) return;
    const dialogType = String(params?.type || "alert");
    const message = String(params?.message ?? "").slice(0, 500);
    const defaultPrompt = typeof params?.defaultPrompt === "string" ? params.defaultPrompt.slice(0, 200) : undefined;
    const action = session.dialogPolicy?.action;
    const accepted = action ? action === "accept" : dialogType === "alert" || dialogType === "beforeunload";
    const promptText = dialogType === "prompt" && accepted
      ? String(session.dialogPolicy?.promptText ?? params?.defaultPrompt ?? "")
      : undefined;
    // Don't queue this behind the in-flight CDP command: that command may be blocked by the dialog.
    sendCDP(source.tabId, "Page.handleJavaScriptDialog", {
      accept: accepted,
      ...(promptText !== undefined ? { promptText } : {})
    }, source.sessionId || null).catch(() => {});
    const dialog = {
      type: dialogType,
      message,
      ...(defaultPrompt ? { defaultPrompt } : {}),
      accepted,
      ...(promptText !== undefined ? { promptText } : {})
    };
    session.lastDialog = dialog;
    session.batchDialogs?.push({ ...dialog, autoDefault: !action });
    return;
  }
  if (method === "Target.attachedToTarget") {
    const childSessionId = params?.sessionId;
    const targetInfo = params?.targetInfo;
    const parentSessionId = source.sessionId || null;
    if (childSessionId && targetInfo && (targetInfo.type === "iframe" || targetInfo.type === "page")) {
      const entry = {
        sessionId: childSessionId,
        targetId: targetInfo.targetId || "",
        parentSessionId,
        url: targetInfo.url || "",
        title: targetInfo.title || "",
        type: targetInfo.type,
        ready: false,
        initPromise: null
      };
      session.childTargets.set(childSessionId, entry);
      entry.initPromise = initChildTargetSession(source.tabId, childSessionId).catch(() => {});
    }
    if (params?.waitingForDebugger && childSessionId) {
      sendCDP(source.tabId, "Runtime.runIfWaitingForDebugger", {}, childSessionId).catch(() => {});
    }
    return;
  }
  if (method === "Target.detachedFromTarget") {
    if (params?.sessionId) {
      observeRecorderLifecycle({ ...source, sessionId: params.sessionId }, session, "Runtime.executionContextsCleared");
      pruneChildTarget(session, params.sessionId);
    }
    return;
  }
  if (method === "Target.targetInfoChanged" && params?.targetInfo?.targetId) {
    for (const info of session.childTargets.values()) {
      if (info.targetId === params.targetInfo.targetId) {
        if (params.targetInfo.url != null) info.url = params.targetInfo.url;
        if (params.targetInfo.title != null) info.title = params.targetInfo.title;
      }
    }
    return;
  }
  if (method === "Runtime.executionContextCreated" && params?.context) {
    const ctx = params.context;
    const frameId = ctx?.auxData?.frameId;
    if (frameId && ctx?.auxData?.isDefault) {
      const key = `${source.sessionId || "top"}:${frameId}`;
      session.executionContexts.set(key, ctx.id);
    }
    return;
  }
  if (method === "Runtime.executionContextDestroyed" && params?.executionContextId != null) {
    const destroyedId = params.executionContextId;
    const prefix = `${source.sessionId || "top"}:`;
    for (const [k, v] of session.executionContexts.entries()) {
      if (k.startsWith(prefix) && v === destroyedId) {
        session.executionContexts.delete(k);
      }
    }
    return;
  }
  if (method === "Runtime.executionContextsCleared") {
    const prefix = `${source.sessionId || "top"}:`;
    for (const k of Array.from(session.executionContexts.keys())) {
      if (k.startsWith(prefix)) {
        session.executionContexts.delete(k);
      }
    }
    return;
  }
  if (method === "Page.fileChooserOpened") {
    clearPendingFileChooser(session, { ...(params || {}), sessionId: source.sessionId || null });
    return;
  }
  if ((method === "Page.frameStartedNavigating" || method === "Page.frameStartedLoading") && !source.sessionId) {
    session.navigating = true;
    sendWS({ type: "tab_url", tabId: source.tabId, loading: true });
    return;
  }
  if (method === "Page.loadEventFired" && !source.sessionId) {
    session.navigating = false;
    return;
  }
  if (method === "Page.frameNavigated" && !source.sessionId && params?.frame && !params.frame.parentId) {
    session.navigating = false;
    const nextLoaderId = params.frame.loaderId || null;
    if (nextLoaderId && nextLoaderId !== session.topLoaderId) {
      // Without an initial loader, a frame event for the URL we already attached to only establishes a baseline.
      if (session.topLoaderId || (params.frame.url && session.url && params.frame.url !== session.url)) {
        session.documentId += 1;
        session.consoleRing = [];
        session.networkRing = [];
        session.networkPending.clear();
      }
      session.topLoaderId = nextLoaderId;
    }
    if (params.frame.url) session.url = params.frame.url;
    sendWS({
      type: "tab_url",
      tabId: source.tabId,
      url: params.frame.url || session.url || "",
      loading: false
    });
    return;
  }
  if (session.privateHandoff && method.startsWith("Network.")) return;
  if (method === "Network.requestWillBeSent") {
    session.networkRequestSeq = (session.networkRequestSeq || 0) + 1;
    if (source.sessionId) return;
    const reqId = params?.requestId;
    const reqType = params?.type || "";
    const reqUrl = params?.request?.url || "";
    if (reqId && (reqType === "XHR" || reqType === "Fetch")) {
      session.networkPending.set(reqId, {
        requestId: reqId,
        url: reqUrl,
        method: params?.request?.method || "GET",
        resourceType: reqType,
        loaderId: params?.loaderId || null,
        documentId: session.documentId,
        timestampMs: Date.now()
      });
      if (session.networkPending.size > 200) {
        const oldestKey = session.networkPending.keys().next().value;
        if (oldestKey != null) session.networkPending.delete(oldestKey);
      }
    }
    return;
  }
  if (method === "Network.responseReceived" && !source.sessionId) {
    const reqId = params?.requestId;
    const pending = reqId ? session.networkPending.get(reqId) : null;
    const loaderId = params?.loaderId || pending?.loaderId || null;
    if (pending && pending.documentId !== session.documentId) return;
    if (!pending && session.topLoaderId && loaderId && loaderId !== session.topLoaderId) return;
    const reqType = params?.type || pending?.resourceType || "";
    const resp = params?.response || {};
    const status = Number(resp.status) || 0;
    const url = resp.url || pending?.url || "";
    const reqMethod = pending?.method || "GET";
    const headers = resp.headers || {};
    let contentType = resp.mimeType || "";
    for (const [k, v] of Object.entries(headers)) {
      if (k.toLowerCase() === "content-type" && typeof v === "string") {
        contentType = v;
        break;
      }
    }
    const isXhrFetch = reqType === "XHR" || reqType === "Fetch" || Boolean(pending);
    if (isXhrFetch) {
      const now = Date.now();
      if (status >= 400) {
        session.networkErrors.push({
          url,
          method: reqMethod,
          status,
          statusText: resp.statusText || "",
          timestampMs: now
        });
        if (session.networkErrors.length > NETWORK_ERRORS_MAX) {
          session.networkErrors.splice(0, session.networkErrors.length - NETWORK_ERRORS_MAX);
        }
      }
      const isJson = /json/i.test(contentType);
      if (reqId && (isJson || status >= 400)) {
        session.networkRing.push({
          url,
          method: reqMethod,
          status,
          contentType,
          requestId: reqId,
          documentId: session.documentId,
          timestampMs: now,
          finished: false,
          bodyLoaded: false,
          body: null
        });
        if (session.networkRing.length > NETWORK_RING_MAX) {
          session.networkRing.splice(0, session.networkRing.length - NETWORK_RING_MAX);
        }
      }
    }
    return;
  }
  if (method === "Network.loadingFinished" && !source.sessionId) {
    if (params?.requestId) {
      const entry = session.networkRing.findLast((entry) => entry.requestId === params.requestId);
      if (entry) entry.finished = true;
      session.networkPending.delete(params.requestId);
    }
    return;
  }
  if (method === "Network.loadingFailed" && !source.sessionId) {
    const reqId = params?.requestId;
    const pending = reqId ? session.networkPending.get(reqId) : null;
    if (reqId) session.networkPending.delete(reqId);
    if (pending && !params?.canceled) {
      session.networkErrors.push({
        url: pending.url,
        method: pending.method,
        status: 0,
        statusText: params?.errorText || "Network error",
        timestampMs: Date.now()
      });
      if (session.networkErrors.length > NETWORK_ERRORS_MAX) {
        session.networkErrors.splice(0, session.networkErrors.length - NETWORK_ERRORS_MAX);
      }
    }
    return;
  }
  if (method === "Page.screencastFrame" && !source.sessionId && params?.data) {
    const sessionId = params.sessionId;
    if (sessionId !== undefined) {
      sendCDP(source.tabId, "Page.screencastFrameAck", { sessionId }).catch(() => {});
    }
    session.lastFrameAt = Date.now();
    session.lastScreencastFrameAt = session.lastFrameAt;
    const capturedAt = params.metadata?.timestamp;
    if (session.privateHandoff || (Number.isFinite(capturedAt) && capturedAt * 1000 < session.handoffEndedAt)) return;
    const activity = session.activity;
    const belongsToActivity = activity && activity.socket === state.ws && Number.isFinite(capturedAt) && capturedAt * 1000 >= activity.startedAt;
    const indicator = tabIndicatorFrameFlag(source.tabId);
    const viewport = effectiveViewport(session);
    sendWS({
      type: "frame",
      tabId: source.tabId,
      requestId: belongsToActivity ? activity.requestId : undefined,
      profileName: state.profileName,
      url: session.url,
      title: session.title,
      viewportWidth: viewport.width,
      viewportHeight: viewport.height,
      jpegBase64: params.data,
      ...(indicator !== undefined ? { indicator } : {})
    });
  }
});

chrome.debugger.onDetach.addListener((source, reason) => {
  if (!source || source.tabId == null) {
    return;
  }
  const detachedTabId = source.tabId;
  const session = state.tabSessions.get(detachedTabId);
  if (source.sessionId) {
    if (session) observeRecorderLifecycle(source, session, "Runtime.executionContextsCleared");
    pruneChildTarget(session, source.sessionId);
    return;
  }
  const canceled = reason === "canceled_by_user";
  if (canceled) {
    state.userCancelledTabs.add(detachedTabId);
    state.tabCancelGeneration.set(detachedTabId, getTabCancelGen(detachedTabId) + 1);
    // Serialize with an in-flight commit. A later explicit command waits for the deletion before restoring.
    storeTabEmulation(detachedTabId, null).catch(() => {});
  }
  revokeRecorder(detachedTabId, canceled ? reason : "detached", { removeListeners: false, resetIdle: false });
  if (!session) {
    if (canceled) sendWS({ type: "stream_stopped", tabId: detachedTabId, reason });
    return;
  }
  if (session.tabIndicator) clearTabIndicatorUserPause(session.tabIndicator, true);
  clearIdleTimer(session);
  stopCapturePump(session);
  clearPendingFileChooser(session, null);
  clearSessionFrameState(session);
  session.streaming = false;
  session.attached = false;
  state.tabSessions.delete(detachedTabId);
  if (state.lastTabId === detachedTabId) {
    const remaining = Array.from(state.tabSessions.keys());
    state.lastTabId = remaining.length > 0 ? remaining[remaining.length - 1] : null;
  }
  sendWS({ type: "stream_stopped", tabId: detachedTabId, reason: canceled ? reason : "detached" });
});

chrome.tabs.onCreated?.addListener((tab) => {
  if (!tab || tab.id == null) return;
  sendWS({
    type: "tab_url",
    tabId: tab.id,
    windowId: tab.windowId ?? null,
    url: tab.url || tab.pendingUrl || "",
    pendingUrl: tab.pendingUrl || null,
    title: tab.title || "",
    active: Boolean(tab.active)
  });
});

chrome.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  const session = state.tabSessions.get(tabId);
  if (session && (changeInfo.url || changeInfo.title || tab)) {
    session.url = tab?.url || changeInfo.url || session.url;
    session.title = tab?.title || changeInfo.title || session.title;
  }
  if (session && changeInfo?.status === "loading") {
    session.navigating = true;
  } else if (session && changeInfo?.status === "complete") {
    session.navigating = false;
  }
  if (changeInfo.url || changeInfo.title || changeInfo.status === "loading" || changeInfo.status === "complete") {
    const loading = changeInfo.status === "loading"
      ? true
      : (changeInfo.status === "complete" ? false : undefined);
    sendWS({
      type: "tab_url",
      tabId,
      windowId: tab?.windowId ?? null,
      url: tab?.url || changeInfo.url || "",
      pendingUrl: tab?.pendingUrl || null,
      title: tab?.title || changeInfo.title || "",
      active: typeof tab?.active === "boolean" ? tab.active : undefined,
      loading
    });
  }
  if (session?.attached && changeInfo?.status === "complete") {
    scheduleVisibilitySync(tabId, { remeasure: true });
    if (session.tabIndicator && (session.tabIndicator.controlled || session.tabIndicator.recording) && !session.tabIndicator.shown) {
      scheduleTabIndicatorRender(tabId);
    }
  }
});

// The user switched tabs, or focused, minimized, restored or resized a window: re-check the attached tabs (at most
// MAX_CONCURRENT_ATTACHED_TABS, two lookups each).
chrome.tabs.onActivated?.addListener(() => scheduleVisibilitySyncForAttachedTabs());
chrome.windows?.onFocusChanged?.addListener(() => scheduleVisibilitySyncForAttachedTabs());
chrome.windows?.onBoundsChanged?.addListener(() => scheduleVisibilitySyncForAttachedTabs({ remeasure: true }));

function forgetClosedTab(tabId) {
  storeTabEmulation(tabId, null).catch(() => {});
  state.userCancelledTabs.delete(tabId);
  revokeRecorder(tabId, "closed", { removeListeners: false, resetIdle: false });
  forgetOwnedTab(tabId).catch(() => {});
  state.tabCancelGeneration.delete(tabId);
  sendWS({ type: "tab_url", tabId, removed: true });
  const session = state.tabSessions.get(tabId);
  if (session) {
    if (session.tabIndicator) clearTabIndicatorUserPause(session.tabIndicator, true);
    clearIdleTimer(session);
    stopCapturePump(session);
    clearPendingFileChooser(session, null);
    clearSessionFrameState(session);
    session.streaming = false;
    session.attached = false;
    state.tabSessions.delete(tabId);
    if (state.lastTabId === tabId) {
      const remaining = Array.from(state.tabSessions.keys());
      state.lastTabId = remaining.length > 0 ? remaining[remaining.length - 1] : null;
    }
    sendWS({ type: "stream_stopped", tabId, reason: "closed" });
  }
}

chrome.tabs.onRemoved.addListener(forgetClosedTab);
chrome.tabs.onReplaced?.addListener((_newTabId, oldTabId) => forgetClosedTab(oldTabId));

// Double requestAnimationFrame settle (~16-33ms on visible tabs, immediate when hidden or in headless/test mocks,
// capped at maxWaitMs so throttled background tabs never stall).
async function waitForAnimationFrames(tabId, maxWaitMs = 40) {
  const session = state.tabSessions.get(tabId);
  if (!session?.attached) return;
  try {
    await Promise.race([
      sendCDP(tabId, "Runtime.evaluate", {
        expression: `new Promise((resolve) => {
          if (typeof requestAnimationFrame !== 'function' || document.visibilityState === 'hidden') {
            resolve(true);
            return;
          }
          let done = false;
          const finish = () => { if (!done) { done = true; resolve(true); } };
          requestAnimationFrame(() => requestAnimationFrame(finish));
          setTimeout(finish, ${Math.max(10, Number(maxWaitMs) || 40)});
        })`,
        returnByValue: true,
        awaitPromise: true
      }),
      sleep(maxWaitMs + 25)
    ]);
  } catch (_) {}
}

async function waitForTabLoad(tabId, timeoutMs = 4500) {
  let completed = false;
  try {
    const existing = await chrome.tabs.get(tabId);
    if (existing?.status === "complete" && existing.url && existing.url !== "about:blank") {
      completed = true;
    }
  } catch (_) {
    return null;
  }

  if (!completed) {
    await new Promise((resolve) => {
      let settled = false;
      const finish = () => {
        if (settled) return;
        settled = true;
        chrome.tabs.onUpdated.removeListener(onUpdated);
        clearTimeout(timer);
        resolve();
      };
      const onUpdated = (updatedTabId, info) => {
        if (updatedTabId === tabId && info.status === "complete") {
          finish();
        }
      };
      const timer = setTimeout(finish, timeoutMs);
      chrome.tabs.onUpdated.addListener(onUpdated);
    });
  }

  // Event-driven settle: double-rAF + MutationObserver only if body is sparse/busy (replaces blind 160ms + 700ms poll).
  const session = state.tabSessions.get(tabId);
  if (session?.attached) {
    await waitForAnimationFrames(tabId, 40);
    try {
      await Promise.race([
        sendCDP(tabId, "Runtime.evaluate", {
          expression: `new Promise((resolve) => {
            const ready = () => {
              const len = (document.body?.innerText || '').trim().length;
              const busy = Boolean(document.querySelector('[aria-busy="true"], [role="progressbar"]'));
              return len >= 60 && !busy;
            };
            if (ready() || typeof MutationObserver !== 'function' || !document.documentElement) {
              resolve(true);
              return;
            }
            let done = false;
            let mo = null;
            const finish = () => {
              if (done) return;
              done = true;
              if (mo) try { mo.disconnect(); } catch (_) {}
              clearTimeout(timer);
              resolve(true);
            };
            mo = new MutationObserver(() => { if (ready()) finish(); });
            mo.observe(document.documentElement, { childList: true, subtree: true, attributes: true, characterData: true });
            const timer = setTimeout(finish, 450);
          })`,
          returnByValue: true,
          awaitPromise: true
        }),
        sleep(500)
      ]);
    } catch (_) {}
  }
  return refreshTabMeta(tabId);
}
