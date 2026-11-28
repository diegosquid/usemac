// Authenticated, in-memory recording. No recorder is persisted or reinstalled on navigation.
const RECORDER_BINDING = "__usemacRecorderEvent";
const RECORDER_KINDS = new Set(["click", "doubleClick", "rightClick", "setValue", "pressKey", "editEnd"]);
const RECORDER_LEASE_MS = 12000;
const RECORDER_MODIFIERS = ["ctrl", "alt", "shift", "meta"];
let recorderCommands = Promise.resolve();
let recorderCleanup = Promise.resolve();

// Serialized into the isolated world, with the DOM query and target-synthesis helpers.
function usemacRecorderPage(command) {
  const slot = "__usemacRecorderListener";
  const previous = globalThis[slot];
  if (command.op !== "install") {
    if (previous?.token !== command.token) return false;
    if (command.op === "renew") previous.renew();
    else previous.remove();
    return true;
  }
  previous?.remove();

  const binding = globalThis[command.binding];
  if (typeof binding !== "function") return false;
  const { recorderId, generation, documentId, token } = command;
  const eventTypes = ["click", "dblclick", "contextmenu", "input", "change", "keydown", "focusout"];
  const targetIds = new WeakMap();
  let nextTargetId = 0;
  let leaseTimer;
  const renew = () => {
    clearTimeout(leaseTimer);
    leaseTimer = setTimeout(remove, command.leaseMs);
  };
  const send = (kind, target, details = {}) => {
    if (!targetIds.has(target)) targetIds.set(target, ++nextTargetId);
    binding(JSON.stringify({
      recorderId, generation, documentId, token, kind, targetId: targetIds.get(target),
      target: kind === "editEnd" ? null : synthesizeDomTarget(target, false), ...details
    }));
  };
  const controlSelector = 'input, textarea, select, [contenteditable]:not([contenteditable="false"])';
  const interactiveSelector = 'button, a[href], input, textarea, select, [role], summary, label';

  function onEvent(event) {
    if (!event.isTrusted) return;
    const path = event.composedPath?.() || [event.target];
    if (path.some((node) => node?.localName === "usemac-tab-indicator")) return;
    const node = path.find((node) => node?.getAttribute);
    if (!node) return;
    const control = node.closest(controlSelector);
    const labelControl = node.closest("label")?.control;
    const field = control || labelControl;
    const target = field || node.closest(interactiveSelector) || node;
    if (event.type === "focusout") {
      if (field) send("editEnd", field);
      return;
    }
    if (event.type === "input" || event.type === "change") {
      if (field) send("setValue", field, { change: event.type === "change" });
      return;
    }
    if (event.type === "keydown") {
      const modifiers = [];
      if (event.ctrlKey) modifiers.push("ctrl");
      if (event.altKey) modifiers.push("alt");
      if (event.shiftKey) modifiers.push("shift");
      if (event.metaKey) modifiers.push("meta");
      let key = ["Enter", "Tab", "Escape"].includes(event.key) ? event.key : null;
      // Physical-key names describe the shortcut without leaking typed/IME/Option text.
      if (!key && !event.getModifierState?.("AltGraph") && (event.ctrlKey || event.altKey || event.metaKey)) {
        const code = event.code || "";
        if (/^Key[A-Z]$/.test(code)) key = code.slice(3);
        else if (/^Digit[0-9]$/.test(code)) key = code.slice(5);
        else if (/^(?:F(?:[1-9]|1[0-9]|2[0-4])|Arrow(?:Up|Down|Left|Right)|Home|End|PageUp|PageDown|Backspace|Delete|Space)$/.test(code)) key = code;
      }
      if (key && !event.repeat && !event.isComposing) {
        send("pressKey", target, { key, modifiers });
      }
      return;
    }
    if (event.type === "dblclick" || event.type === "contextmenu") {
      send(event.type === "dblclick" ? "doubleClick" : "rightClick", target);
      return;
    }
    const editableClick = Boolean(field && !["button", "submit", "reset", "image"].includes(field.type));
    send("click", target, { editableClick });
  }

  function remove() {
    clearTimeout(leaseTimer);
    for (const type of eventTypes) document.removeEventListener(type, onEvent, true);
    if (globalThis[slot]?.token === token) delete globalThis[slot];
  }

  for (const type of eventTypes) document.addEventListener(type, onEvent, true);
  globalThis[slot] = { token, renew, remove };
  renew();
  return true;
}

const RECORDER_PAGE_SOURCE = `function(command) {
  ${QUERY_DEEP_HELPER_JS}
  ${synthesizeDomTarget.toString()}
  return (${usemacRecorderPage.toString()})(command);
}`;
const RECORDER_CONTROL_SOURCE = usemacRecorderPage.toString();

function recorderURL(raw) {
  try {
    const url = new URL(raw);
    if (url.protocol === "https:" || url.protocol === "http:") return (url.origin + url.pathname).slice(0, 2048);
  } catch (_) {}
  return null;
}

function recorderIsCurrent(record, session) {
  return state.recorder === record && state.authState === "ready" && state.ws === record.socket &&
    state.tabSessions.get(record.tabId) === session && session.attached &&
    !session.privateHandoff && session.documentId === record.documentId;
}

function recorderPageCommand(record, frame, op) {
  return tabIndicatorCDP(record.tabId, "Runtime.callFunctionOn", {
    functionDeclaration: op === "install" ? RECORDER_PAGE_SOURCE : RECORDER_CONTROL_SOURCE,
    executionContextId: frame.executionContextId,
    arguments: [{ value: {
      op, token: record.token,
      ...(op === "install" ? {
        binding: RECORDER_BINDING, recorderId: record.recorderId,
        generation: record.generation, documentId: record.documentId, leaseMs: RECORDER_LEASE_MS
      } : {})
    } }],
    returnByValue: true,
    silent: true
  }, frame.cdpSessionId);
}

function revokeRecorder(tabId, reason, { removeListeners = true, resetIdle = true, notify = true } = {}) {
  const record = state.recorder;
  if (!record || (tabId != null && tabId !== record.tabId)) return recorderCleanup;
  if (reason === "stopped_by_user") flushRecorderClick(record);
  state.recorder = null;
  clearInterval(record.heartbeat);
  clearTimeout(record.clickTimer);
  const session = state.tabSessions.get(record.tabId);
  if (session?.tabIndicator) {
    session.tabIndicator.recording = false;
    scheduleTabIndicatorRender(record.tabId);
  }
  if (resetIdle && session?.attached && !session.privateHandoff) {
    // Restart idle accounting without claiming the tab on behalf of an agent that never used it.
    resetIdleTimer(record.tabId, { markControlled: false });
  }
  if (notify && record.ready && state.ws === record.socket) {
    sendWS({
      type: "record_revoked", recorderId: record.recorderId, generation: record.generation,
      tabId: record.tabId, reason
    });
  }
  if (removeListeners) {
    recorderCleanup = (async () => {
      await Promise.allSettled([...record.frames.values()].map((frame) => recorderPageCommand(record, frame, "remove")));
      await Promise.allSettled([...record.bindingSessions].map((cdpSessionId) =>
        tabIndicatorCDP(record.tabId, "Runtime.removeBinding", { name: RECORDER_BINDING }, cdpSessionId)
      ));
    })();
  }
  return recorderCleanup;
}

function emitRecordedEvent(record, frame, kind, details = {}) {
  const session = state.tabSessions.get(record.tabId);
  if (!session || !record.ready || !recorderIsCurrent(record, session)) return;
  sendWS({
    type: "recorded_event",
    event: {
      recorderId: record.recorderId, generation: record.generation, seq: ++record.seq, tabId: record.tabId,
      cdpSessionId: frame?.cdpSessionId || null, frameId: frame?.frameId || null,
      documentId: record.documentId, kind, url: recorderURL(frame?.url || session.url),
      timestampMs: Date.now(), ...details
    }
  });
}

function handleRecorderBinding(source, session, params) {
  const record = state.recorder;
  if (!record || record.tabId !== source.tabId || !record.ready || !recorderIsCurrent(record, session)) return;
  const frame = record.frames.get(`${source.sessionId || "top"}:${params.executionContextId}`);
  if (!frame || typeof params.payload !== "string" || params.payload.length > 5000) return;
  const ind = session.tabIndicator;
  if (ind?.agentPointerDepth > 0 || ind?.agentKeyboardDepth > 0 ||
      Date.now() < Math.max(ind?.suppressPointerUntil || 0, ind?.suppressKeyboardUntil || 0)) return;
  let payload;
  try { payload = JSON.parse(params.payload); } catch (_) { return; }
  if (payload?.token !== record.token || payload.recorderId !== record.recorderId ||
      payload.generation !== record.generation || payload.documentId !== record.documentId ||
      !RECORDER_KINDS.has(payload.kind)) return;

  if (!Number.isSafeInteger(payload.targetId) || payload.targetId < 1) return;
  const sameTarget = (event) => event?.frame === frame && event.targetId === payload.targetId;
  if (payload.kind === "editEnd") {
    if (sameTarget(record.edited)) record.edited = null;
    return;
  }
  const target = sanitizeSemanticTarget(payload.target);
  if (!target) return;
  if (payload.kind === "pressKey") {
    const key = payload.key;
    const modifiers = Array.isArray(payload.modifiers) ? RECORDER_MODIFIERS.filter((name) => payload.modifiers.includes(name)) : [];
    const ordinary = ["Enter", "Tab", "Escape"].includes(key);
    const shortcut = typeof key === "string" && /^(?:[A-Z0-9]|F(?:[1-9]|1[0-9]|2[0-4])|Arrow(?:Up|Down|Left|Right)|Home|End|PageUp|PageDown|Backspace|Delete|Space)$/.test(key)
      && modifiers.some((name) => name !== "shift");
    if (ordinary || shortcut) {
      flushRecorderClick(record);
      emitRecordedEvent(record, frame, payload.kind, { target, key, modifiers });
    }
    return;
  }

  if (payload.kind === "setValue" || payload.kind === "doubleClick" || payload.kind === "rightClick") {
    if (sameTarget(record.pendingClick)) clearRecorderClick(record);
    else flushRecorderClick(record);
    if (payload.kind === "setValue") {
      if (!sameTarget(record.edited)) emitRecordedEvent(record, frame, "setValue", { target });
      record.edited = payload.change === true ? null : { frame, targetId: payload.targetId };
    } else {
      emitRecordedEvent(record, frame, payload.kind, { target });
    }
    return;
  }

  if (!sameTarget(record.pendingClick)) flushRecorderClick(record);
  else clearRecorderClick(record);
  if (!sameTarget(record.edited)) record.edited = null;
  record.pendingClick = { frame, targetId: payload.targetId, target };
  // Authenticate and suppress agent input on arrival, before delaying the click for coalescence.
  // Editable clicks wait for the next interaction, so a slow first keystroke still becomes one setValue.
  if (payload.editableClick !== true) record.clickTimer = setTimeout(() => flushRecorderClick(record), 400);
}

function clearRecorderClick(record) {
  clearTimeout(record.clickTimer);
  record.clickTimer = null;
  record.pendingClick = null;
}

function flushRecorderClick(record) {
  const pending = record.pendingClick;
  clearRecorderClick(record);
  if (pending) emitRecordedEvent(record, pending.frame, "click", { target: pending.target });
}

function recordHumanStep(tabId) {
  const record = state.recorder;
  if (record?.tabId !== tabId) return;
  flushRecorderClick(record);
  emitRecordedEvent(record, record.mainFrame, "humanStep", { reason: "Complete this step manually" });
}

function observeRecorderLifecycle(source, session, method, params) {
  const record = state.recorder;
  if (!record || record.tabId !== session.tabId) return;
  const contextsLost = method === "Runtime.executionContextsCleared" || method === "Runtime.executionContextDestroyed";
  if (!contextsLost && method !== "Page.frameNavigated") return;
  const belongs = (frame) => frame.cdpSessionId === (source.sessionId || null);
  const navigated = method === "Page.frameNavigated" && params?.frame &&
    ((!source.sessionId && !params.frame.parentId) ||
      [...record.frames.values()].some((frame) => belongs(frame) && frame.frameId === params.frame.id));
  if (navigated || (contextsLost && [...record.frames.values()].some((frame) => belongs(frame) &&
      (method === "Runtime.executionContextsCleared" || frame.executionContextId === params?.executionContextId)))) {
    flushRecorderClick(record);
    revokeRecorder(record.tabId, "navigation");
  }
}

async function installRecorderFrame(record, session, frame, cdpSessionId) {
  const assertCurrent = () => { if (!recorderIsCurrent(record, session)) throw CANCELLED_ERROR; };
  assertCurrent();
  if (!record.bindingSessions.has(cdpSessionId)) {
    record.bindingSessions.add(cdpSessionId);
    await tabIndicatorCDP(record.tabId, "Runtime.addBinding", {
      name: RECORDER_BINDING, executionContextName: TAB_INDICATOR_WORLD
    }, cdpSessionId);
    assertCurrent();
  }
  const world = await tabIndicatorCDP(record.tabId, "Page.createIsolatedWorld", {
    frameId: frame.id, worldName: TAB_INDICATOR_WORLD, grantUniveralAccess: false
  }, cdpSessionId);
  assertCurrent();
  if (!Number.isInteger(world?.executionContextId)) throw new Error("Could not create the recorder context.");
  const context = {
    cdpSessionId, frameId: frame.id, executionContextId: world.executionContextId, url: frame.url
  };
  record.frames.set(`${cdpSessionId || "top"}:${context.executionContextId}`, context);
  const result = await recorderPageCommand(record, context, "install");
  assertCurrent();
  if (result?.result?.value !== true) throw new Error("Could not install the recorder listener.");
  return context;
}

async function startRecorder(msg, socket) {
  const { recorderId, generation, tabId } = msg;
  if (typeof recorderId !== "string" || !recorderId || recorderId.length > 128 ||
      !Number.isSafeInteger(generation) || generation < 0 || !Number.isInteger(tabId)) {
    throw { code: "INVALID_ARGUMENT", message: "Recording requires recorderId, generation, and tabId." };
  }
  if (state.recorder) throw { code: "INVALID_ARGUMENT", message: "A recorder is already active." };
  await recorderCleanup;
  return enqueueTabCommand(tabId, async () => {
    if (state.authState !== "ready" || state.ws !== socket) throw CANCELLED_ERROR;
    const tab = await assertTabScriptable(tabId);
    if (!tab) throw { code: "INVALID_ARGUMENT", message: "Recording requires an existing Chrome tab." };
    const session = getOrCreateTabSession(tabId);
    if (session.privateHandoff || state.authState !== "ready" || state.ws !== socket) throw CANCELLED_ERROR;
    state.userCancelledTabs.delete(tabId);
    const record = {
      recorderId, generation, tabId, socket, seq: 0, ready: false, documentId: session.documentId,
      token: UsemacBridgeAuth.randomNonceHex(), frames: new Map(), bindingSessions: new Set()
    };
    state.recorder = record;
    clearIdleTimer(session);
    try {
      await ensureAttached(tabId);
      if (!recorderIsCurrent(record, session)) throw CANCELLED_ERROR;
      const tree = await tabIndicatorCDP(tabId, "Page.getFrameTree", {});
      const top = tree?.frameTree;
      if (!top?.frame?.id) throw new Error("The recorder could not identify the top document.");
      record.mainFrame = await installRecorderFrame(record, session, { ...top.frame, url: top.frame.url || tab.url }, null);

      // Same-process frames use distinct execution contexts. OOPIFs also have their own CDP session IDs.
      async function installChildren(node, cdpSessionId) {
        for (const child of node.childFrames || []) {
          if (!child.frame?.id) continue;
          if ([...session.childTargets.values()].some((target) => target.targetId === child.frame.id)) continue;
          await installRecorderFrame(record, session, child.frame, cdpSessionId);
          await installChildren(child, cdpSessionId);
        }
      }
      await installChildren(top, null);
      for (const [childId, child] of session.childTargets) {
        if (child.type !== "iframe") continue;
        try {
          const tree = (await tabIndicatorCDP(tabId, "Page.getFrameTree", {}, childId))?.frameTree;
          if (!tree?.frame?.id) continue;
          await installRecorderFrame(record, session, { ...tree.frame, url: tree.frame.url || child.url }, childId);
          await installChildren(tree, childId);
        } catch (error) {
          if (session.childTargets.has(childId)) throw error;
        }
      }
      if (!recorderIsCurrent(record, session)) throw CANCELLED_ERROR;
      record.ready = true;
      // A debugger detached by Chrome cannot run cleanup; its isolated listener expires without renewals.
      record.heartbeat = setInterval(async () => {
        const results = await Promise.allSettled([...record.frames.values()].map((frame) =>
          recorderPageCommand(record, frame, "renew")
        ));
        if (state.recorder === record &&
            results.some((result) => result.status !== "fulfilled" || result.value?.result?.value !== true)) {
          revokeRecorder(tabId, "listener_lost");
        }
      }, RECORDER_LEASE_MS / 3);
      const ind = tabIndicatorState(session);
      clearTabIndicatorUserPause(ind);
      ind.recording = true;
      scheduleTabIndicatorRender(tabId);
      return record;
    } catch (error) {
      if (state.recorder === record) await revokeRecorder(tabId, "start_failed", { notify: false });
      throw error;
    }
  });
}

function dispatchRecorderMessage(msg) {
  if (state.authState !== "ready") return;
  const socket = state.ws;
  recorderCommands = recorderCommands.then(async () => {
    const current = () => state.authState === "ready" && state.ws === socket;
    if (!current()) return;
    try {
      let record;
      if (msg.type === "record_start") {
        record = await startRecorder(msg, socket);
        if (state.recorder !== record) throw CANCELLED_ERROR;
      } else {
        record = state.recorder;
        if (!record || msg.recorderId !== record.recorderId ||
            (msg.generation != null && msg.generation !== record.generation)) {
          throw { code: "INVALID_ARGUMENT", message: "The recorder is not active." };
        }
        if (msg.type === "record_stop") flushRecorderClick(record);
        if (state.recorder === record) await revokeRecorder(record.tabId, msg.type, { notify: false });
      }
      if (current()) sendWS({
        id: msg.id, type: "record_ack", ok: true, recorderId: record.recorderId,
        generation: record.generation, tabId: record.tabId
      });
    } catch (error) {
      if (current()) sendWS({
        id: msg.id, type: "record_ack", ok: false, recorderId: msg.recorderId,
        generation: msg.generation, tabId: msg.tabId,
        error: { code: error?.code || "EXTENSION_ERROR", message: error?.message || String(error) }
      });
    }
  });
}
