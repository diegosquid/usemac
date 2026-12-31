// Profile identity, pairing, and the daemon WebSocket connection.

async function resolveProfileInfo(forceRefresh = false) {
  if (state.profileInitialized && !forceRefresh) {
    return { profileName: state.profileName };
  }

  let storedName = "";
  try {
    const stored = await chrome.storage.local.get(["profileName"]);
    if (typeof stored?.profileName === "string") {
      storedName = stored.profileName.trim();
    }
  } catch (_) {}

  state.profileName = storedName || defaultProfileName();
  state.profileInitialized = true;
  return { profileName: state.profileName };
}

async function loadPairingKey(forceRefresh = false) {
  if (state.keyLoaded && !forceRefresh) {
    return state.bridgeKeyBytes;
  }

  let storedKey = "";
  try {
    const stored = await chrome.storage.local.get(["bridgeKey"]);
    if (typeof stored?.bridgeKey === "string") {
      storedKey = stored.bridgeKey;
    }
  } catch (_) {}

  const keyBytes = UsemacBridgeAuth.parsePairingKey(storedKey);
  state.bridgeKeyBytes = keyBytes;
  state.hasKey = keyBytes !== null;
  state.keyLoaded = true;
  return keyBytes;
}

function sendWS(payload) {
  if (!state.ws || state.ws.readyState !== WebSocket.OPEN) {
    return false;
  }
  if (state.authState !== "ready" && !PRE_READY_ALLOWED_TYPES.has(payload?.type)) {
    return false;
  }
  try {
    state.ws.send(JSON.stringify(payload));
    return true;
  } catch (_) {
    return false;
  }
}

let extensionInstanceIdPromise = null;

function getOrCreateExtensionInstanceId() {
  if (!extensionInstanceIdPromise) {
    extensionInstanceIdPromise = (async () => {
      const stored = await chrome.storage.local.get(["usemacExtensionInstanceId"]);
      const existing = stored?.usemacExtensionInstanceId;
      if (typeof existing === "string" && /^[0-9a-f]{32}$/.test(existing)) return existing;
      const bytes = crypto.getRandomValues(new Uint8Array(16));
      const id = Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
      await chrome.storage.local.set({ usemacExtensionInstanceId: id });
      return id;
    })().catch(() => {
      // Don't advertise a transient identity if storage is unavailable. Retry on the next hello.
      extensionInstanceIdPromise = null;
      return undefined;
    });
  }
  return extensionInstanceIdPromise;
}

async function sendHello(socket = state.ws) {
  await resolveProfileInfo();
  const keyBytes = await loadPairingKey(true);
  const extensionInstanceId = await getOrCreateExtensionInstanceId();
  if (!socket || state.ws !== socket || socket.readyState !== WebSocket.OPEN) {
    return;
  }
  const clientNonce = UsemacBridgeAuth.randomNonceHex();
  state.pendingClientNonce = clientNonce;
  state.handshakeKeyBytes = keyBytes;
  state.awaitingAuthResult = false;
  state.authState = keyBytes ? "authenticating" : "unpaired";
  sendWS({
    type: "hello",
    protocol: PROTOCOL_VERSION,
    capabilities: ["console", "emulation", "recorder", "human_handoff", "tab_activity", "scoped_tab_cleanup", "site_rules", "cdp_ax"],
    extensionVersion: EXTENSION_VERSION,
    extensionId: typeof chrome.runtime.id === "string" ? chrome.runtime.id : undefined,
    extensionInstanceId,
    profileName: state.profileName,
    clientNonce,
    hasKey: Boolean(keyBytes),
    browser: BROWSER_FLAVOR
  });
}

async function sendProfileInfo(includeTabsSnapshot = false) {
  if (state.authState !== "ready") {
    return;
  }
  await resolveProfileInfo();
  let allTabs = [];
  try {
    const queried = await chrome.tabs.query({});
    if (Array.isArray(queried)) allTabs = queried;
  } catch (_) {}
  if (state.authState !== "ready") {
    return;
  }
  sendWS({
    type: "profile_info",
    profileName: state.profileName,
    tabCount: allTabs.length
  });
  if (includeTabsSnapshot) {
    let usemacGroupIds = new Set();
    let ownedIds = new Set();
    try {
      usemacGroupIds = await legacyGroupIds();
    } catch (_) {}
    try {
      await ownedTabIdsUpdates;
      ownedIds = await loadOwnedTabIds();
    } catch (_) {}
    if (state.authState !== "ready") {
      return;
    }
    sendWS({
      type: "tabs_snapshot",
      lastTabId: state.lastTabId ?? null,
      tabs: allTabs
        .filter((t) => Number.isInteger(t?.id))
        .map((t) => ({
          tabId: t.id,
          url: effectiveTabUrl(t),
          loading: Boolean(t.status === "loading" || t.pendingUrl),
          active: Boolean(t.active),
          usemac: Boolean(ownedIds.has(t.id) || (t.groupId != null && usemacGroupIds.has(t.groupId)))
        }))
    });
  }
}

function stopPingTimer() {
  if (state.pingTimer) {
    clearInterval(state.pingTimer);
    state.pingTimer = null;
  }
}

function startPingTimer() {
  stopPingTimer();
  state.pingTimer = setInterval(() => {
    sendWS({ type: "ping", ts: Date.now() });
  }, PING_INTERVAL_MS);
}

function scheduleReconnect(overrideDelayMs = null) {
  if (state.reconnectTimer) {
    return;
  }
  const delay = overrideDelayMs != null
    ? overrideDelayMs
    : Math.min(MAX_RECONNECT_DELAY_MS, Math.round(1500 * Math.pow(1.4, state.reconnectAttempts)));
  if (overrideDelayMs == null) {
    state.reconnectAttempts += 1;
  }
  state.reconnectTimer = setTimeout(() => {
    state.reconnectTimer = null;
    connectWS();
  }, delay);
}

// Moves to the next port of BRIDGE_PORTS and says whether there was one. After the last port it starts over at the
// first and returns false: the whole cycle failed, so the caller waits (backoff) before dialing again.
function advanceBridgePort() {
  if (state.portIndex < BRIDGE_PORTS.length - 1) {
    state.portIndex += 1;
    return true;
  }
  state.portIndex = 0;
  return false;
}

function cancelDisconnectedSessionWork() {
  state.siteRules = null;
  revokeRecorder(null, "bridge_disconnected");
  handleCancel(null, null).catch(() => {});
  clearAllTabIndicatorUserPauses(true);
}

function enterKeyMismatch(socket) {
  const wasCurrent = Boolean(socket && state.ws === socket);
  if (wasCurrent) {
    try {
      socket.onopen = null;
      socket.onmessage = null;
      socket.onerror = null;
      socket.onclose = null;
      socket.close();
    } catch (_) {}
    state.ws = null;
  }
  state.wsState = "disconnected";
  state.authState = "key_mismatch";
  cancelDisconnectedSessionWork();
  state.pendingClientNonce = null;
  state.handshakeKeyBytes = null;
  state.awaitingAuthResult = false;
  stopPingTimer();
  if (state.reconnectTimer) {
    clearTimeout(state.reconnectTimer);
    state.reconnectTimer = null;
  }
  // A failed proof only rules out this port's server: the app may be on the other port (a stranger on the legacy
  // port cannot stop the extension from reaching UseMac). The pause comes once every port has been tried.
  if (wasCurrent) {
    state.connectedPort = null;
    if (advanceBridgePort()) {
      state.nextReconnectAllowedAt = 0;
      scheduleReconnect(0);
      return;
    }
  }
  state.nextReconnectAllowedAt = Date.now() + KEY_MISMATCH_RETRY_MS;
  scheduleReconnect(KEY_MISMATCH_RETRY_MS);
}

async function handleChallenge(socket, msg) {
  if (
    state.ws !== socket ||
    state.authState !== "authenticating" ||
    state.awaitingAuthResult ||
    !state.pendingClientNonce ||
    !state.handshakeKeyBytes
  ) {
    return;
  }

  const clientNonce = state.pendingClientNonce;
  const keyBytes = state.handshakeKeyBytes;
  const serverNonce = msg.serverNonce;
  const receivedServerProof = msg.serverProof;

  if (!UsemacBridgeAuth.isNonceHex(serverNonce) || !UsemacBridgeAuth.isNonceHex(receivedServerProof)) {
    enterKeyMismatch(socket);
    return;
  }

  let expectedServerProof;
  let proofForServer;
  try {
    expectedServerProof = await UsemacBridgeAuth.serverProof(keyBytes, clientNonce, serverNonce);
    if (state.ws !== socket || state.authState !== "authenticating" || state.pendingClientNonce !== clientNonce) {
      return;
    }
    if (!UsemacBridgeAuth.timingSafeEqualHex(expectedServerProof, receivedServerProof)) {
      enterKeyMismatch(socket);
      return;
    }
    proofForServer = await UsemacBridgeAuth.clientProof(keyBytes, clientNonce, serverNonce);
  } catch (_) {
    if (state.ws === socket) {
      enterKeyMismatch(socket);
    }
    return;
  }

  if (state.ws !== socket || state.authState !== "authenticating" || state.pendingClientNonce !== clientNonce) {
    return;
  }

  state.pendingClientNonce = null;
  state.handshakeKeyBytes = null;
  state.awaitingAuthResult = true;
  sendWS({
    type: "auth",
    clientProof: proofForServer
  });
}

function connectWS(force = false) {
  if (force) {
    state.nextReconnectAllowedAt = 0;
    state.portIndex = 0;
  } else if (Date.now() < state.nextReconnectAllowedAt) {
    if (!state.reconnectTimer) {
      scheduleReconnect(Math.max(1000, state.nextReconnectAllowedAt - Date.now()));
    }
    return;
  }

  // The keepalive can replace a closing socket before its onclose callback runs.
  if (state.ws && (force || state.ws.readyState === WebSocket.CLOSING || state.ws.readyState === WebSocket.CLOSED)) {
    cancelDisconnectedSessionWork();
    try {
      state.ws.onopen = null;
      state.ws.onmessage = null;
      state.ws.onerror = null;
      state.ws.onclose = null;
      state.ws.close();
    } catch (_) {}
    state.ws = null;
    state.pendingClientNonce = null;
    state.handshakeKeyBytes = null;
    state.awaitingAuthResult = false;
    if (state.authState === "ready") {
      state.authState = state.hasKey ? "authenticating" : "unpaired";
    }
    stopPingTimer();
  }

  if (state.reconnectTimer) {
    clearTimeout(state.reconnectTimer);
    state.reconnectTimer = null;
  }

  if (
    state.ws &&
    (state.ws.readyState === WebSocket.OPEN || state.ws.readyState === WebSocket.CONNECTING)
  ) {
    return;
  }

  state.wsState = "connecting";
  const port = BRIDGE_PORTS[state.portIndex] ?? BRIDGE_PORTS[0];
  // Set once this port's server answers the handshake (`challenge`, `pairing_required`, ...): it speaks the bridge
  // protocol. A socket closed before that moves on to the next port at once.
  let heardFromServer = false;
  let handshakeTimer = null;
  const stopHandshakeTimer = () => {
    if (handshakeTimer) {
      clearTimeout(handshakeTimer);
      handshakeTimer = null;
    }
  };
  let socket;
  try {
    socket = new WebSocket(bridgeURL(port));
  } catch (_) {
    state.wsState = "disconnected";
    if (advanceBridgePort()) {
      scheduleReconnect(0);
    } else if (state.authState === "key_mismatch") {
      state.nextReconnectAllowedAt = Date.now() + KEY_MISMATCH_RETRY_MS;
      scheduleReconnect(KEY_MISMATCH_RETRY_MS);
    } else {
      scheduleReconnect();
    }
    return;
  }

  state.ws = socket;

  socket.onopen = () => {
    if (state.ws !== socket) return;
    state.wsState = "connected";
    state.connectedPort = port;
    state.lastPongAt = Date.now();
    startPingTimer();
    handshakeTimer = setTimeout(() => {
      handshakeTimer = null;
      if (state.ws === socket && !heardFromServer) {
        try {
          socket.close();
        } catch (_) {}
      }
    }, state.handshakeTimeoutMs);
    sendHello(socket);
  };

  socket.onmessage = (event) => {
    if (state.ws !== socket || typeof event.data !== "string") return;
    let msg;
    try {
      msg = JSON.parse(event.data);
    } catch (_) {
      return;
    }

    if (!heardFromServer && ["challenge", "pairing_required", "auth_failed", "ready"].includes(msg.type)) {
      heardFromServer = true;
      stopHandshakeTimer();
      state.reconnectAttempts = 0;
    }

    if (msg.type === "pong") {
      state.lastPongAt = Date.now();
      return;
    }

    if (msg.type === "ping") {
      sendWS({ type: "pong", ts: msg.ts ?? Date.now() });
      return;
    }

    if (msg.type === "pairing_required") {
      if (state.authState === "ready") cancelDisconnectedSessionWork();
      state.authState = "unpaired";
      state.pendingClientNonce = null;
      state.handshakeKeyBytes = null;
      state.awaitingAuthResult = false;
      return;
    }

    if (msg.type === "challenge") {
      handleChallenge(socket, msg);
      return;
    }

    if (msg.type === "ready") {
      if (state.authState === "authenticating" && state.awaitingAuthResult) {
        state.authState = "ready";
        state.awaitingAuthResult = false;
        state.nextReconnectAllowedAt = 0;
        state.appExtensionStatus = msg.extensionStatus && typeof msg.extensionStatus === "object" ? msg.extensionStatus : null;
        state.appBrowser = browserFromApp(msg);
        state.siteRules = msg.siteRules && typeof msg.siteRules === "object"
          ? normalizeSiteRulesPayload(msg.siteRules)
          : null;
        if (Array.isArray(msg.ownedTabIds) && msg.ownedTabIds.length > 0) {
          syncOwnedTabIdsFromDaemon(msg.ownedTabIds);
        }
        sendProfileInfo(true);
      } else if (state.authState === "authenticating") {
        enterKeyMismatch(socket);
      }
      return;
    }

    if (msg.type === "auth_failed") {
      enterKeyMismatch(socket);
      return;
    }

    if (state.authState !== "ready") {
      return;
    }

    if (msg.type === "cancel") {
      handleCancel(msg.tabId ?? null, msg.requestId ?? null);
      return;
    }

    if (msg.type === "tab_control") {
      handleTabControlMessage(msg);
      return;
    }

    if (["record_start", "record_stop", "record_cancel"].includes(msg.type)) {
      dispatchRecorderMessage(msg);
      return;
    }

    if (msg.type === "sync_owned_tabs") {
      syncOwnedTabIdsFromDaemon(msg.tabIds);
      return;
    }

    if (msg.type === "site_rules") {
      state.siteRules = msg.siteRules && typeof msg.siteRules === "object"
        ? normalizeSiteRulesPayload(msg.siteRules)
        : null;
      return;
    }

    if (msg.type === "request" && msg.id && msg.command) {
      dispatchDaemonRequest(msg);
    }
  };

  socket.onerror = () => {
    // onclose handles state transition and reconnect scheduling
  };

  socket.onclose = () => {
    stopHandshakeTimer();
    if (state.ws !== socket) return;
    state.ws = null;
    state.wsState = "disconnected";
    state.connectedPort = null;
    cancelDisconnectedSessionWork();
    state.pendingClientNonce = null;
    state.handshakeKeyBytes = null;
    state.awaitingAuthResult = false;
    stopPingTimer();
    // Refused, or a server that never answered the handshake: try the next port right away. After a session with
    // UseMac ended (the app quit or restarted), start over at the first port.
    let tryNextPort = false;
    if (heardFromServer) {
      state.portIndex = 0;
    } else {
      tryNextPort = advanceBridgePort();
    }
    if (tryNextPort) {
      if (state.authState !== "key_mismatch") {
        state.authState = state.hasKey ? "authenticating" : "unpaired";
      }
      state.nextReconnectAllowedAt = 0;
      scheduleReconnect(0);
    } else if (state.authState === "key_mismatch") {
      state.nextReconnectAllowedAt = Date.now() + KEY_MISMATCH_RETRY_MS;
      scheduleReconnect(KEY_MISMATCH_RETRY_MS);
    } else {
      state.authState = state.hasKey ? "authenticating" : "unpaired";
      scheduleReconnect();
    }
  };
}

function ensureConnected() {
  if (state.reconnectTimer || Date.now() < state.nextReconnectAllowedAt) {
    return;
  }
  if (!state.ws || state.ws.readyState === WebSocket.CLOSED || state.ws.readyState === WebSocket.CLOSING) {
    connectWS();
  }
}
