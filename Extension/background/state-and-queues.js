// Shared worker state, tab sessions, command queues, and cancellation.

// The UseMac app listens on 23222. Apps before 1.4.0 listen only on 49222, the legacy port, which sits in macOS's
// ephemeral range where other apps can be given it. The extension dials 23222 first and falls back to 49222
// (docs/BRIDGE-PROTOCOL.md, Transport).
const BRIDGE_HOST = "127.0.0.1";
const BRIDGE_PORTS = Object.freeze([23222, 49222]);
const BRIDGE_PATH = "/usemac-bridge";
// A server on a bridge port that accepts the WebSocket but answers `hello` with neither `challenge` nor
// `pairing_required` within this time is not UseMac: the extension closes it and tries the next port.
const HANDSHAKE_TIMEOUT_MS = 5000;

function bridgeEndpoint(port) {
  return `${BRIDGE_HOST}:${port}`;
}

function bridgeURL(port) {
  return `ws://${bridgeEndpoint(port)}${BRIDGE_PATH}`;
}
const PROTOCOL_VERSION = 2;
// Reported to the UseMac app in the hello message; read from the manifest so it never goes stale.
const EXTENSION_VERSION = (() => {
  try {
    const manifest = chrome.runtime.getManifest();
    return manifest.version_name || manifest.version || "unknown";
  } catch (_) {
    return "unknown";
  }
})();
const KEEPALIVE_ALARM = "usemac-keepalive";
// These defaults are only reported when a page could not be measured; they are never applied to the tab.
const FALLBACK_VIEWPORT_WIDTH = 1280;
const FALLBACK_VIEWPORT_HEIGHT = 800;
// Below this (CSS px, either side) a measured size is not usable: a tab Chrome has not laid out yet.
const MIN_USABLE_VIEWPORT = 100;
const IDLE_TIMEOUT_MS = 180000;
const CAPTURE_INTERVAL_MS = 240;
const CAPTURE_STALE_MS = 220;
const PREVIEW_MIN_INTERVAL_MS = 400;
const SCREENCAST_MIN_INTERVAL_MS = 150;
const CAPTURE_IDLE_SLOW_AFTER_MS = 5000;
const CAPTURE_IDLE_SLOW_INTERVAL_MS = 1000;
const CAPTURE_IDLE_STOP_AFTER_MS = 15000;
// Mutable timing table (tests shorten idle/throttle windows without sleeping real seconds).
const PREVIEW_TIMING = {
  captureIntervalMs: CAPTURE_INTERVAL_MS,
  captureStaleMs: CAPTURE_STALE_MS,
  idleSlowAfterMs: CAPTURE_IDLE_SLOW_AFTER_MS,
  idleSlowIntervalMs: CAPTURE_IDLE_SLOW_INTERVAL_MS,
  idleStopAfterMs: CAPTURE_IDLE_STOP_AFTER_MS,
  minPreviewIntervalMs: PREVIEW_MIN_INTERVAL_MS,
  screencastMinIntervalMs: SCREENCAST_MIN_INTERVAL_MS
};
const DEFAULT_SCREENSHOT_MAX_WIDTH = 1280;
const DEFAULT_SCREENSHOT_MAX_HEIGHT = 800;
const NETWORK_RING_MAX = 25;
const NETWORK_ERRORS_MAX = 50;
const CONSOLE_RING_MAX = 100;
const CONSOLE_ERRORS_MAX = 50;
const CONSOLE_FLOOD_WINDOW_MS = 1000;
const CONSOLE_FLOOD_MAX_EVENTS = 200;
const CONSOLE_FLOOD_MAX_BYTES = 65536;
const DOWNLOAD_CACHE_MAX = 40;
const DOWNLOAD_HISTORY_MS = 24 * 60 * 60 * 1000;
const PAGE_DOWNLOAD_MAX = 30;
const PAGE_DOWNLOAD_TTL_MS = 15000;
const PAGE_DOWNLOAD_MATCH_MS = 2000;
const PREVIEW_DEBOUNCE_MS = 80;
const PING_INTERVAL_MS = 20000;
const MAX_RECONNECT_DELAY_MS = 30000;
const KEY_MISMATCH_RETRY_MS = 30000;
const CANCEL_POLL_SLICE_MS = 100;
const CANCELLED_MESSAGE = "Cancelled by UseMac";
const CANCELLED_ERROR = Object.freeze({ code: "CANCELLED", message: CANCELLED_MESSAGE });
const URL_BLOCKED_ERROR = Object.freeze({ code: "URL_BLOCKED", message: "Only http(s) URLs can be opened." });
const PRE_READY_ALLOWED_TYPES = new Set(["hello", "auth", "ping", "pong"]);

const MAX_CONCURRENT_ATTACHED_TABS = 8;

const state = {
  ws: null,
  wsState: "disconnected", // "disconnected" | "connecting" | "connected"
  authState: "unpaired", // "unpaired" | "authenticating" | "ready" | "key_mismatch"
  hasKey: false,
  keyLoaded: false,
  bridgeKeyBytes: null,
  pendingClientNonce: null,
  handshakeKeyBytes: null,
  awaitingAuthResult: false,
  nextReconnectAllowedAt: 0,
  reconnectAttempts: 0,
  reconnectTimer: null,
  portIndex: 0, // index in BRIDGE_PORTS of the port the next connect dials
  connectedPort: null, // the port of the open socket, for the popup
  handshakeTimeoutMs: HANDSHAKE_TIMEOUT_MS, // tests shorten it
  pingTimer: null,
  lastPongAt: 0,
  profileName: "Chrome",
  profileInitialized: false,
  userCancelledTabs: new Set(),
  recorder: null,
  appBrowser: null, // { name, bundleId } from the app's `ready` (browserFromApp)
  tabSessions: new Map(), // tabId -> session
  tabQueues: new Map(), // tabId -> Promise
  cancelGeneration: 0,
  tabCancelGeneration: new Map(), // tabId -> number
  cancelledRequestIds: new Set(), // bounded set of requestIds cancelled individually on timeout
  lastTabId: null,
  downloads: new Map(), // id -> download meta
  downloadTabById: new Map(),
  refreshingDownloads: new Map(),
  downloadSearchesInFlight: 0,
  erasedDownloads: new Set(), // tombstones only while a search can still return the erased item
  downloadCreationSequence: 0,
  pendingPageDownloads: [],
  activeDownloadClicks: new Set(),
  openQueue: Promise.resolve()
};

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function clamp(val, min, max) {
  return Math.max(min, Math.min(max, val));
}

function getOrCreateTabSession(tabId) {
  let session = state.tabSessions.get(tabId);
  if (!session) {
    session = {
      tabId,
      attached: false,
      streaming: false,
      lastFrameAt: 0,
      capturePumpTimer: null,
      captureInFlight: false,
      lastPreviewCaptureAt: 0,
      idleTimer: null,
      // Whether the user can see the tab (see isTabVisibleToUser). Only decides where preview frames come from.
      visibleToUser: false,
      // The page's real size, as last measured: { width, height, scale, zoom } (see refreshLiveViewport).
      liveViewport: null,
      // A visible tab whose window is covered polls again (see checkCoveredWhileVisible).
      lastScreencastFrameAt: 0,
      lastScreencastEmitAt: 0,
      lastActivityEndedAt: 0,
      lastPreviewRequestId: null,
      pumpStartedAt: 0,
      previewPendingAfterActivity: false,
      coveredWhileVisible: false,
      coverProbeAt: 0,
      coverProbeInFlight: false,
      stallWatchTimer: null,
      visibilitySyncQueued: false,
      visibilitySyncRemeasure: false,
      cursor: { x: 640, y: 400 },
      pendingFileChooser: null,
      dialogPolicy: null,
      batchDialogs: null,
      lastDialog: null,
      enabledDomains: new Set(), // `${sessionId||"top"}:${domain}`
      enablingDomains: new Map(), // `${sessionId||"top"}:${domain}` -> Promise<boolean>
      axEnabled: false,
      lastAXUpdateMs: 0,
      axLoadCompleteAt: 0,
      axWaiters: new Set(),
      loadWaiters: new Set(),
      topFrameId: null,
      lifecycle: {
        lastNavStartedAt: 0,
        domContentLoadedAt: 0,
        loadEventAt: 0,
        navigatedWithinDocumentAt: 0,
        firstContentfulPaintAt: 0,
        firstMeaningfulPaintAt: 0,
        networkIdleAt: 0,
        lastLifecycleEventAt: 0,
        readyForCurrentNav: false
      },
      childTargets: new Map(), // childSessionId -> { sessionId, targetId, parentSessionId, url, title, type, ready, initPromise }
      executionContexts: new Map(), // `${sessionId||"top"}:${frameId}` -> default main-world contextId
      elementFrameMap: new Map(), // "@bN" -> { sessionId, contextId, frameId, parentSessionId, offsetX, offsetY, url, ancestors }
      elementBackendNodes: new Map(), // "@bN" -> { backendNodeId, frameId, targetId, rect }
      backendToRef: new Map(), // identity -> "@bN"
      frameSlots: new Map(), // frameId -> stable slot number >= 1 for non-colliding parallel @bN ranges
      nextFrameSlot: 1,
      lastChildFrames: [], // cached visible child frames from latest discovery
      lastSnapshot: null, // { url, elementsById: Map<id, ElementNode>, tablesHash, textHash, timestampMs }
      networkPending: new Map(), // requestId -> { requestId, url, method, resourceType, timestampMs }
      networkRing: [], // last 25 XHR/Fetch JSON responses for the current document
      networkErrors: [], // recent 4xx/5xx or failed XHR/Fetch responses
      consoleRing: [],
      consoleErrors: [],
      consoleSeq: 0,
      consoleDroppedCount: 0,
      consoleRepeatedCount: 0,
      consoleWindowStartMs: 0,
      consoleWindowEvents: 0,
      consoleWindowBytes: 0,
      consoleWindow: [],
      privateHandoff: false,
      handoffEpoch: 0,
      handoffEndedAt: 0,
      emulation: null,
      emulationGeneration: 0,
      emulationQueue: Promise.resolve(),
      documentId: 1,
      topLoaderId: null,
      navigating: false,
      previewDebounceTimer: null,
      url: "",
      title: "",
      lastActiveAt: Date.now()
    };
    state.tabSessions.set(tabId, session);
  }
  return session;
}

function enqueueOpenCommand(fn) {
  const next = state.openQueue.then(fn, fn);
  state.openQueue = next.catch(() => {});
  return next;
}

// `countsAsActivity: false` queues housekeeping (visibility syncs) without making the tab look recently used,
// so it does not change which session gets evicted.
function enqueueTabCommand(tabId, fn, { countsAsActivity = true } = {}) {
  const session = state.tabSessions.get(tabId);
  if (session && countsAsActivity) {
    session.lastActiveAt = Date.now();
  }
  const prev = state.tabQueues.get(tabId) || Promise.resolve();
  const next = prev.then(fn, fn);
  const settled = next.catch(() => {});
  state.tabQueues.set(tabId, settled);
  settled.finally(() => {
    if (state.tabQueues.get(tabId) === settled) {
      state.tabQueues.delete(tabId);
    }
  });
  return next;
}

function getTabCancelGen(tabId) {
  return state.tabCancelGeneration.get(tabId) || 0;
}

function createCancelToken(tabId, globalGenOverride = null, tabGenOverride = null, requestId = null) {
  return {
    globalGen: globalGenOverride != null ? globalGenOverride : state.cancelGeneration,
    tabGen: tabGenOverride != null ? tabGenOverride : (tabId != null ? getTabCancelGen(tabId) : 0),
    requestId: typeof requestId === "string" && requestId ? requestId : null
  };
}

function isCancelled(tabId, cancelToken) {
  if (!cancelToken) return false;
  if (cancelToken.requestId && state.cancelledRequestIds.has(cancelToken.requestId)) {
    return true;
  }
  if (state.cancelGeneration > cancelToken.globalGen) {
    return true;
  }
  if (tabId != null && getTabCancelGen(tabId) > cancelToken.tabGen) {
    return true;
  }
  return false;
}

async function sleepCancellable(ms, tabId, cancelToken) {
  const deadline = Date.now() + Math.max(0, ms);
  while (true) {
    if (isCancelled(tabId, cancelToken)) {
      throw CANCELLED_ERROR;
    }
    const remaining = deadline - Date.now();
    if (remaining <= 0) {
      break;
    }
    await sleep(Math.min(CANCEL_POLL_SLICE_MS, remaining));
  }
  if (isCancelled(tabId, cancelToken)) {
    throw CANCELLED_ERROR;
  }
}

function handleCancel(targetTabId = null, requestId = null) {
  if (typeof requestId === "string" && requestId) {
    state.cancelledRequestIds.add(requestId);
    if (state.cancelledRequestIds.size > 128) {
      const oldest = state.cancelledRequestIds.values().next().value;
      if (oldest != null) state.cancelledRequestIds.delete(oldest);
    }
    if (targetTabId == null) {
      return Promise.resolve();
    }
  }
  if (targetTabId != null && typeof targetTabId !== "number") {
    return Promise.resolve();
  }
  if (targetTabId == null) {
    state.cancelGeneration += 1;
    const tabIds = new Set([...state.tabSessions.keys(), ...state.tabQueues.keys()]);
    const detachPromises = [];
    for (const id of tabIds) {
      const session = state.tabSessions.get(id);
      if (session) {
        clearPendingFileChooser(session, null);
      }
      detachPromises.push(enqueueTabCommand(id, () => stopStreamingAndDetach(id, true)));
    }
    return Promise.all(detachPromises);
  }

  state.tabCancelGeneration.set(targetTabId, getTabCancelGen(targetTabId) + 1);
  const session = state.tabSessions.get(targetTabId);
  if (session) {
    clearPendingFileChooser(session, null);
  }
  return enqueueTabCommand(targetTabId, () => stopStreamingAndDetach(targetTabId, true));
}
