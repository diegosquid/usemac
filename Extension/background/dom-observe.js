// Frame indexes, 2-wave native CDP Accessibility + DOMSnapshot observation, and cached JS runtime fallback.

const CDP_SNAPSHOT_STYLES = Object.freeze([
  "opacity",
  "overlay",
  "visibility",
  "display",
  "cursor",
  "overflow-x",
  "overflow-y"
]);

const CDP_AX_FRAME_TIMEOUT_MS = 500;
const CDP_AX_OOPIF_TOTAL_TIMEOUT_MS = 1000;
const DOM_OBSERVER_RUNTIME_VERSION = 1;

const SENSITIVE_AUTOCOMPLETE_TOKENS = new Set([
  "cc-number",
  "cc-csc",
  "cc-exp",
  "cc-exp-month",
  "cc-exp-year",
  "one-time-code",
  "current-password",
  "new-password"
]);

const OVERLAY_DISMISS_REGEX =
  /^(x|×|✕|✖|fechar|close|não|nao|agora não|agora nao|recusar|rejeitar|dispensar|cancelar|dismiss|no thanks|not now|reject|reject all|decline|skip)$/i;
const OVERLAY_ACCEPT_CONSENT_REGEX =
  /^(accept|accept all|allow all|agree|i agree|got it|ok|aceitar|aceitar todos|concordo|entendi)$/i;
const OVERLAY_COOKIE_REGEX =
  /cookie|consent|gdpr|onetrust|cookiebot|didomi|quantcast|privacy-banner|lgpd/i;
const OVERLAY_COOKIE_TEXT_REGEX =
  /cookie|consent|gdpr|privacy|privacidade|lgpd|we use cookies|usamos cookies/i;

function ensureObserveSessionCaches(session) {
  if (!session) return;
  const docId = session.documentId || 1;
  if (session._observeCacheDocId !== docId) {
    session._observeCacheDocId = docId;
    session.backendToRef = new Map(); // `${targetKey}:${backendNodeId}` -> "@bN"
    session.elementBackendNodes = new Map(); // "@bN" -> { backendNodeId, frameId, targetId, sessionId, rect }
    session.nextBackendRefCounter = 1;
    session.domRuntimeInstalled = new Map(); // frameKey -> docId
    session._cdpAxUnavailable = false;
  } else {
    if (!session.backendToRef) session.backendToRef = new Map();
    if (!session.elementBackendNodes) session.elementBackendNodes = new Map();
    if (!Number.isFinite(session.nextBackendRefCounter) || session.nextBackendRefCounter < 1) {
      session.nextBackendRefCounter = 1;
    }
    if (!session.domRuntimeInstalled) session.domRuntimeInstalled = new Map();
  }
  if (!session.axEnabledSessions) session.axEnabledSessions = new Set();
}

function raceWithTimeout(promise, timeoutMs, fallbackValue = null) {
  if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
    return Promise.resolve(fallbackValue);
  }
  let timer = null;
  const timeoutPromise = new Promise((resolve) => {
    timer = setTimeout(() => {
      timer = null;
      resolve(fallbackValue);
    }, timeoutMs);
  });
  return Promise.race([
    Promise.resolve(promise)
      .then((val) => {
        if (timer) {
          clearTimeout(timer);
          timer = null;
        }
        return val;
      })
      .catch(() => {
        if (timer) {
          clearTimeout(timer);
          timer = null;
        }
        return fallbackValue;
      }),
    timeoutPromise
  ]);
}

async function ensureAccessibilityDomain(tabId, session, cdpSessionId = null) {
  ensureObserveSessionCaches(session);
  const key = cdpSessionId || "top";
  if (session.axEnabledSessions.has(key)) return true;
  try {
    if (typeof ensureDomainEnabled === "function") {
      await ensureDomainEnabled(tabId, "Accessibility", cdpSessionId);
    } else {
      await sendCDP(tabId, "Accessibility.enable", {}, cdpSessionId);
    }
    session.axEnabledSessions.add(key);
    if (!cdpSessionId) session.axEnabled = true;
    return true;
  } catch (_) {
    return false;
  }
}

function syncRefCounterFromElements(session, elements) {
  if (!session || !Array.isArray(elements)) return;
  let maxNum = session.nextBackendRefCounter || 1;
  for (let i = 0; i < elements.length; i++) {
    const id = elements[i]?.id;
    if (typeof id === "string" && id.startsWith("@b")) {
      const n = parseInt(id.slice(2), 10);
      if (Number.isFinite(n) && n >= maxNum) maxNum = n + 1;
    }
  }
  session.nextBackendRefCounter = maxNum;
}

function allocateStableBackendRef(session, targetKey, backendNodeId, frameId, cdpSessionId, rect, frameMeta) {
  ensureObserveSessionCaches(session);
  const identity = `${targetKey}:${backendNodeId}`;
  let refId = session.backendToRef.get(identity);
  if (!refId) {
    refId = `@b${session.nextBackendRefCounter++}`;
    session.backendToRef.set(identity, refId);
  }
  session.elementBackendNodes.set(refId, {
    backendNodeId,
    frameId: frameId || null,
    targetId: targetKey,
    sessionId: cdpSessionId || null,
    rect: rect || null
  });
  if (frameMeta) {
    session.elementFrameMap.set(refId, frameMeta);
  }
  return refId;
}

function cleanObserveText(str, maxLen = 140) {
  if (str == null) return null;
  const s = String(str).replace(/\s+/g, " ").trim();
  if (!s) return null;
  return s.length > maxLen ? s.slice(0, maxLen) + "..." : s;
}

function normalizeObserveMatchText(str) {
  if (str == null) return "";
  let s = String(str);
  try {
    s = s.normalize("NFD").replace(/[\u0300-\u036f]/g, "");
  } catch (_) {}
  return s.toLowerCase().replace(/\s+/g, " ").trim();
}

function isSensitiveAutocomplete(acAttr) {
  if (!acAttr) return false;
  const tokens = String(acAttr).toLowerCase().split(/\s+/);
  for (let i = 0; i < tokens.length; i++) {
    if (SENSITIVE_AUTOCOMPLETE_TOKENS.has(tokens[i])) return true;
  }
  return false;
}

function mapUseMacActionsForRole(role) {
  if (role === "AXTextField") return ["AXConfirm", "AXSetValue"];
  if (role === "AXHeading") return [];
  if (role === "AXFileUpload") return ["AXUploadFile"];
  return ["AXPress"];
}

function mapAxRoleToUseMacRole(axRole, domMeta) {
  const r = String(axRole || "").toLowerCase();
  const tag = domMeta?.tag || "";
  const inputType = domMeta?.type || "";
  if (tag === "input" && inputType === "file") return "AXFileUpload";
  if (r === "link") return "AXLink";
  if (r === "checkbox" || r === "switch" || r === "menuitemcheckbox") return "AXCheckBox";
  if (r === "radio" || r === "tab" || r === "menuitemradio") return "AXRadioButton";
  if (r === "combobox" || r === "listbox" || r === "popupbutton" || r === "menulistpopup") return "AXPopUpButton";
  if (r === "menuitem" || r === "option" || r === "treeitem" || r === "menulistoption") return "AXMenuItem";
  if (r === "slider") return "AXSlider";
  if (r === "textbox" || r === "searchbox" || r === "spinbutton" || r === "password") return "AXTextField";
  if (r === "button" || r === "togglebutton" || r === "disclosuretriangle") return "AXButton";
  if (r === "heading") {
    if (!tag || tag === "h1" || tag === "h2" || tag === "h3" || domMeta?.roleAttr === "heading") return "AXHeading";
    return null;
  }
  if (tag === "a" && domMeta?.href != null) return "AXLink";
  if (tag === "button" || tag === "summary") return "AXButton";
  if (tag === "select") return "AXPopUpButton";
  if (tag === "textarea" || domMeta?.contentEditable) return "AXTextField";
  if (tag === "input") {
    if (inputType === "checkbox") return "AXCheckBox";
    if (inputType === "radio") return "AXRadioButton";
    if (inputType === "button" || inputType === "submit" || inputType === "reset") return "AXButton";
    if (inputType !== "hidden") return "AXTextField";
  }
  return null;
}

function axRoleMatchesFilter(mappedRole, axRole, domMeta, wantedRole) {
  if (!wantedRole) return true;
  const w = normalizeObserveMatchText(wantedRole);
  if (!w) return true;
  const mr = normalizeObserveMatchText(mappedRole || "");
  const ar = normalizeObserveMatchText(axRole || "");
  const tag = normalizeObserveMatchText(domMeta?.tag || "");
  const domRole = normalizeObserveMatchText(domMeta?.roleAttr || "");
  if (w === mr || (ar && w === ar) || (tag && w === tag) || (domRole && w === domRole)) return true;
  const stripped = w.startsWith("ax") ? w.slice(2) : w;
  const mrStripped = mr.startsWith("ax") ? mr.slice(2) : mr;
  if (stripped === mrStripped) return true;
  const aliases = {
    btn: "axbutton", button: "axbutton",
    link: "axlink", a: "axlink",
    input: "axtextfield", textbox: "axtextfield", textfield: "axtextfield", textarea: "axtextfield", searchbox: "axtextfield", text: "axtextfield",
    checkbox: "axcheckbox", switch: "axcheckbox",
    radio: "axradiobutton", tab: "axradiobutton",
    select: "axpopupbutton", combobox: "axpopupbutton", dropdown: "axpopupbutton", popup: "axpopupbutton", listbox: "axpopupbutton",
    menuitem: "axmenuitem", option: "axmenuitem", treeitem: "axmenuitem",
    heading: "axheading", h1: "axheading", h2: "axheading", h3: "axheading",
    slider: "axslider",
    file: "axfileupload", fileupload: "axfileupload"
  };
  return Boolean(aliases[stripped] && aliases[stripped] === mr);
}

// ====================================================================================================
// PART 1: 2-Wave Native C++ CDP Observation (DOMSnapshot.captureSnapshot + Accessibility.getFullAXTree)
// ====================================================================================================

function resolveSnapshotString(strings, idxOrStr) {
  if (typeof idxOrStr === "string") return idxOrStr;
  if (typeof idxOrStr === "number" && idxOrStr >= 0 && idxOrStr < strings.length) {
    return strings[idxOrStr] || "";
  }
  return "";
}

function parseRareStringMap(rare, strings) {
  const map = new Map();
  if (!rare || !Array.isArray(rare.index) || !Array.isArray(rare.value)) return map;
  const len = Math.min(rare.index.length, rare.value.length);
  for (let i = 0; i < len; i++) {
    map.set(rare.index[i], resolveSnapshotString(strings, rare.value[i]));
  }
  return map;
}

function parseRareIntMap(rare) {
  const map = new Map();
  if (!rare || !Array.isArray(rare.index) || !Array.isArray(rare.value)) return map;
  const len = Math.min(rare.index.length, rare.value.length);
  for (let i = 0; i < len; i++) {
    map.set(rare.index[i], rare.value[i]);
  }
  return map;
}

function parseRareBoolSet(rare) {
  const set = new Set();
  if (!rare || !Array.isArray(rare.index)) return set;
  for (let i = 0; i < rare.index.length; i++) {
    set.add(rare.index[i]);
  }
  return set;
}

function parseOpacityValue(raw) {
  if (raw == null || raw === "") return 1;
  const n = parseFloat(raw);
  return Number.isFinite(n) ? n : 1;
}

function round1(n) {
  return Math.round((Number(n) || 0) * 10) / 10;
}

function parseDOMSnapshotDocuments(snapshotRes, topVpW, topVpH, baseOffsetX = 0, baseOffsetY = 0, skipScrollables = false, snapshotScale = 1) {
  const invScale = Number(snapshotScale) > 0 ? (1 / Number(snapshotScale)) : 1;
  const strings = Array.isArray(snapshotRes?.strings) ? snapshotRes.strings : [];
  const documents = Array.isArray(snapshotRes?.documents) ? snapshotRes.documents : [];
  const domByBackendId = new Map();
  const excludedBackendIds = new Set();
  const childDocOffsetsByFrameId = new Map(); // frameId -> { offsetX, offsetY, width, height, url, title, docIdx }
  const docOffsets = new Map(); // docIdx -> { offsetX, offsetY }
  docOffsets.set(0, { offsetX: baseOffsetX, offsetY: baseOffsetY });

  const iframeNodesWithoutContentDoc = [];
  const scrollableCandidates = [];
  const overlayCandidates = [];
  const fileInputNodes = [];
  const parsedDocs = [];
  let hasHtmlTables = false;
  let hasAriaGrids = false;
  let mainMeta = null;

  for (let docIdx = 0; docIdx < documents.length; docIdx++) {
    const doc = documents[docIdx];
    if (!doc || !doc.nodes) continue;
    const nodes = doc.nodes;
    const layout = doc.layout || {};
    const nodeCount = Math.max(
      Array.isArray(nodes.nodeType) ? nodes.nodeType.length : 0,
      Array.isArray(nodes.nodeName) ? nodes.nodeName.length : 0,
      Array.isArray(nodes.backendNodeId) ? nodes.backendNodeId.length : 0
    );
    const parentIndex = Array.isArray(nodes.parentIndex) ? nodes.parentIndex : [];
    const nodeTypes = Array.isArray(nodes.nodeType) ? nodes.nodeType : [];
    const nodeNames = Array.isArray(nodes.nodeName) ? nodes.nodeName : [];
    const nodeValues = Array.isArray(nodes.nodeValue) ? nodes.nodeValue : [];
    const backendNodeIds = Array.isArray(nodes.backendNodeId) ? nodes.backendNodeId : [];
    const attrsList = Array.isArray(nodes.attributes) ? nodes.attributes : [];

    const shadowRootTypes = parseRareStringMap(nodes.shadowRootType, strings);
    const inputValues = parseRareStringMap(nodes.inputValue, strings);
    const textValues = parseRareStringMap(nodes.textValue, strings);
    const inputChecked = parseRareBoolSet(nodes.inputChecked);
    const isClickableSet = parseRareBoolSet(nodes.isClickable);
    const contentDocIndexMap = parseRareIntMap(nodes.contentDocumentIndex);

    const docUrl = resolveSnapshotString(strings, doc.documentURL);
    const docTitle = resolveSnapshotString(strings, doc.title);
    const docFrameId = resolveSnapshotString(strings, doc.frameId) || null;
    const scrollOffsetX = (Number(doc.scrollOffsetX) || 0) * invScale;
    const scrollOffsetY = (Number(doc.scrollOffsetY) || 0) * invScale;
    const baseOff = docOffsets.get(docIdx) || { offsetX: baseOffsetX, offsetY: baseOffsetY };

    // Map DOM node index -> primary layout index (preferring non-zero bounds when multiple layout boxes exist).
    const layoutNodeIndices = Array.isArray(layout.nodeIndex) ? layout.nodeIndex : [];
    const layoutStyles = Array.isArray(layout.styles) ? layout.styles : [];
    const layoutBounds = Array.isArray(layout.bounds) ? layout.bounds : [];
    const layoutClientRects = Array.isArray(layout.clientRects) ? layout.clientRects : [];
    const layoutScrollRects = Array.isArray(layout.scrollRects) ? layout.scrollRects : [];
    const nodeToLayoutIdx = new Map();
    for (let li = 0; li < layoutNodeIndices.length; li++) {
      const ni = layoutNodeIndices[li];
      const existing = nodeToLayoutIdx.get(ni);
      if (existing == null) {
        nodeToLayoutIdx.set(ni, li);
      } else {
        const eb = layoutBounds[existing];
        const nb = layoutBounds[li];
        const eArea = eb ? (Number(eb[2]) || 0) * (Number(eb[3]) || 0) : 0;
        const nArea = nb ? (Number(nb[2]) || 0) * (Number(nb[3]) || 0) : 0;
        if (nArea > eArea) nodeToLayoutIdx.set(ni, li);
      }
    }

    // Parse minimal attributes & style per node once.
    const nodeAttrs = new Array(nodeCount);
    const nodeTags = new Array(nodeCount);
    const nodeStyle = new Array(nodeCount);
    for (let ni = 0; ni < nodeCount; ni++) {
      const tag = resolveSnapshotString(strings, nodeNames[ni]).toLowerCase();
      nodeTags[ni] = tag;
      const rawAttrs = attrsList[ni];
      let attrs = null;
      if (Array.isArray(rawAttrs) && rawAttrs.length >= 2) {
        attrs = {};
        for (let a = 0; a + 1 < rawAttrs.length; a += 2) {
          const k = resolveSnapshotString(strings, rawAttrs[a]).toLowerCase();
          if (
            k === "id" || k === "type" || k === "placeholder" || k === "href" ||
            k === "class" || k === "role" || k === "name" || k === "title" ||
            k === "alt" || k === "aria-label" || k === "aria-modal" || k === "aria-hidden" ||
            k === "autocomplete" || k === "accept" || k === "multiple" || k === "disabled" ||
            k === "open" || k === "contenteditable" || k === "src" || k === "aria-rowindex"
          ) {
            attrs[k] = resolveSnapshotString(strings, rawAttrs[a + 1]);
          }
        }
      }
      nodeAttrs[ni] = attrs;

      const li = nodeToLayoutIdx.get(ni);
      if (li != null) {
        const stRow = layoutStyles[li] || [];
        nodeStyle[ni] = {
          li,
          opacity: parseOpacityValue(resolveSnapshotString(strings, stRow[0])),
          overlay: resolveSnapshotString(strings, stRow[1]).toLowerCase(),
          visibility: resolveSnapshotString(strings, stRow[2]).toLowerCase(),
          display: resolveSnapshotString(strings, stRow[3]).toLowerCase(),
          cursor: resolveSnapshotString(strings, stRow[4]).toLowerCase(),
          overflowX: resolveSnapshotString(strings, stRow[5]).toLowerCase(),
          overflowY: resolveSnapshotString(strings, stRow[6]).toLowerCase()
        };
      } else {
        nodeStyle[ni] = null;
      }
    }

    // Memoized exclusion propagation: closed shadow roots + <usemac-tab-indicator> (tag OR id).
    const excludedState = new Int8Array(nodeCount); // 0=unknown, 1=keep, 2=excluded
    function isNodeExcluded(ni) {
      if (ni < 0 || ni >= nodeCount) return false;
      const cached = excludedState[ni];
      if (cached !== 0) return cached === 2;
      excludedState[ni] = 1; // cycle guard
      const tag = nodeTags[ni];
      const srType = (shadowRootTypes.get(ni) || "").toLowerCase();
      const domId = (nodeAttrs[ni]?.id || "").toLowerCase();
      if (
        srType === "closed" ||
        tag === "usemac-tab-indicator" ||
        domId === "usemac-tab-indicator"
      ) {
        excludedState[ni] = 2;
        return true;
      }
      const p = parentIndex[ni];
      if (typeof p === "number" && p >= 0 && p !== ni && isNodeExcluded(p)) {
        excludedState[ni] = 2;
        return true;
      }
      return false;
    }

    // Memoized display:none and opacity:0 propagation (respecting top-layer overlay:"auto" escaping opacity:0).
    const displayHiddenState = new Int8Array(nodeCount); // 0=unknown, 1=visible, 2=display:none
    function isDisplayHidden(ni) {
      if (ni < 0 || ni >= nodeCount) return false;
      const cached = displayHiddenState[ni];
      if (cached !== 0) return cached === 2;
      displayHiddenState[ni] = 1;
      const st = nodeStyle[ni];
      if (st && st.display === "none") {
        displayHiddenState[ni] = 2;
        return true;
      }
      const p = parentIndex[ni];
      if (typeof p === "number" && p >= 0 && p !== ni && isDisplayHidden(p)) {
        displayHiddenState[ni] = 2;
        return true;
      }
      return false;
    }

    const opacityHiddenState = new Int8Array(nodeCount); // 0=unknown, 1=visible, 2=opacity:0
    function isOpacityHidden(ni) {
      if (ni < 0 || ni >= nodeCount) return false;
      const cached = opacityHiddenState[ni];
      if (cached !== 0) return cached === 2;
      opacityHiddenState[ni] = 1;
      const st = nodeStyle[ni];
      if (st && st.opacity <= 0) {
        opacityHiddenState[ni] = 2;
        return true;
      }
      // Top-layer dialog/popover (`overlay: "auto"`) escapes ancestor `opacity: 0`!
      if (st && st.overlay === "auto") {
        return false;
      }
      const p = parentIndex[ni];
      if (typeof p === "number" && p >= 0 && p !== ni && isOpacityHidden(p)) {
        opacityHiddenState[ni] = 2;
        return true;
      }
      return false;
    }

    let htmlOverflowY = "";
    let bodyOverflowY = "";

    for (let ni = 0; ni < nodeCount; ni++) {
      const bId = backendNodeIds[ni];
      const excluded = isNodeExcluded(ni);
      if (excluded) {
        if (typeof bId === "number" && bId > 0) excludedBackendIds.add(bId);
        continue;
      }

      const tag = nodeTags[ni];
      const attrs = nodeAttrs[ni];
      const st = nodeStyle[ni];
      const dispHidden = isDisplayHidden(ni);
      const opHidden = isOpacityHidden(ni);
      const visHidden = Boolean(st && (st.visibility === "hidden" || st.visibility === "collapse"));
      const hidden = dispHidden || opHidden || visHidden;

      if (docIdx === 0) {
        if (tag === "html" && st) htmlOverflowY = st.overflowY;
        if (tag === "body" && st) bodyOverflowY = st.overflowY;
      }

      let bounds = null;
      let clientRect = null;
      let scrollRect = null;
      if (st != null) {
        const rb = layoutBounds[st.li];
        if (Array.isArray(rb) && rb.length >= 4) {
          bounds = {
            x: round1((Number(rb[0]) || 0) * invScale - scrollOffsetX + baseOff.offsetX),
            y: round1((Number(rb[1]) || 0) * invScale - scrollOffsetY + baseOff.offsetY),
            width: round1((Number(rb[2]) || 0) * invScale),
            height: round1((Number(rb[3]) || 0) * invScale)
          };
        }
        const rc = layoutClientRects[st.li];
        if (Array.isArray(rc) && rc.length >= 4) {
          clientRect = { width: (Number(rc[2]) || 0) * invScale, height: (Number(rc[3]) || 0) * invScale };
        }
        const rs = layoutScrollRects[st.li];
        if (Array.isArray(rs) && rs.length >= 4) {
          scrollRect = {
            left: (Number(rs[0]) || 0) * invScale,
            top: (Number(rs[1]) || 0) * invScale,
            width: (Number(rs[2]) || 0) * invScale,
            height: (Number(rs[3]) || 0) * invScale
          };
        }
      }

      const typeAttr = (attrs?.type || (tag === "input" ? "text" : "")).toLowerCase();
      const roleAttr = (attrs?.role || "").toLowerCase();
      const acAttr = attrs?.autocomplete || "";
      const isSensitiveInput = (tag === "input" || tag === "textarea") && (typeAttr === "password" || isSensitiveAutocomplete(acAttr));
      const contentEditable = attrs?.contenteditable === "true" || attrs?.contenteditable === "";

      const meta = {
        backendNodeId: typeof bId === "number" && bId > 0 ? bId : null,
        nodeIdx: ni,
        docIdx,
        frameId: docFrameId,
        tag,
        domId: attrs?.id || null,
        type: typeAttr,
        placeholder: attrs?.placeholder || null,
        href: attrs?.href != null ? attrs.href : null,
        className: attrs?.class || "",
        roleAttr,
        nameAttr: attrs?.name || null,
        titleAttr: attrs?.title || null,
        altAttr: attrs?.alt || null,
        ariaLabel: attrs?.["aria-label"] || null,
        ariaModal: attrs?.["aria-modal"] || null,
        openAttr: attrs && Object.prototype.hasOwnProperty.call(attrs, "open"),
        accept: attrs?.accept || null,
        multiple: attrs && Object.prototype.hasOwnProperty.call(attrs, "multiple"),
        disabledAttr: attrs && Object.prototype.hasOwnProperty.call(attrs, "disabled"),
        contentEditable,
        isSensitiveInput,
        inputValue: inputValues.has(ni) ? inputValues.get(ni) : null,
        textValue: textValues.has(ni) ? textValues.get(ni) : null,
        inputChecked: inputChecked.has(ni),
        isClickable: isClickableSet.has(ni),
        display: st?.display || "",
        visibility: st?.visibility || "",
        opacity: st ? st.opacity : 1,
        overlay: st?.overlay || "",
        cursor: st?.cursor || "",
        overflowX: st?.overflowX || "",
        overflowY: st?.overflowY || "",
        displayHidden: dispHidden,
        opacityHidden: opHidden,
        visibilityHidden: visHidden,
        hidden,
        bounds
      };

      if (meta.backendNodeId != null) {
        domByBackendId.set(meta.backendNodeId, meta);
      }

      // Link same-origin child documents & record OOPIF iframe bounds.
      if (tag === "iframe" || tag === "frame") {
        const childDocIdx = contentDocIndexMap.get(ni);
        if (typeof childDocIdx === "number" && childDocIdx > docIdx && childDocIdx < documents.length) {
          const childOff = bounds
            ? { offsetX: bounds.x, offsetY: bounds.y }
            : { offsetX: baseOff.offsetX, offsetY: baseOff.offsetY };
          docOffsets.set(childDocIdx, childOff);
          const childDoc = documents[childDocIdx];
          const childFid = resolveSnapshotString(strings, childDoc?.frameId) || null;
          if (childFid && bounds && !hidden && bounds.width >= 32 && bounds.height >= 20) {
            childDocOffsetsByFrameId.set(childFid, {
              offsetX: bounds.x,
              offsetY: bounds.y,
              width: bounds.width,
              height: bounds.height,
              url: resolveSnapshotString(strings, childDoc?.documentURL) || attrs?.src || "",
              title: attrs?.title || attrs?.["aria-label"] || attrs?.name || resolveSnapshotString(strings, childDoc?.title) || "",
              docIdx: childDocIdx
            });
          }
        } else if (bounds && !hidden && bounds.width >= 32 && bounds.height >= 20) {
          iframeNodesWithoutContentDoc.push({
            backendNodeId: meta.backendNodeId,
            src: attrs?.src || "",
            title: attrs?.title || attrs?.["aria-label"] || attrs?.name || "",
            bounds
          });
        }
      }

      // Track <input type="file"> even when hidden behind dropzones.
      if (tag === "input" && typeAttr === "file" && meta.backendNodeId != null) {
        let anchorRect = bounds;
        if (!anchorRect || anchorRect.width < 2 || anchorRect.height < 2 || hidden) {
          let p = parentIndex[ni];
          for (let d = 0; d < 3 && typeof p === "number" && p >= 0; d++) {
            const pst = nodeStyle[p];
            if (pst) {
              const pb = layoutBounds[pst.li];
              if (Array.isArray(pb) && (Number(pb[2]) || 0) * invScale >= 16 && (Number(pb[3]) || 0) * invScale >= 16) {
                anchorRect = {
                  x: round1((Number(pb[0]) || 0) * invScale - scrollOffsetX + baseOff.offsetX),
                  y: round1((Number(pb[1]) || 0) * invScale - scrollOffsetY + baseOff.offsetY),
                  width: round1((Number(pb[2]) || 0) * invScale),
                  height: round1((Number(pb[3]) || 0) * invScale)
                };
                break;
              }
            }
            p = parentIndex[p];
          }
        }
        fileInputNodes.push({ meta, anchorRect: anchorRect || { x: 0, y: 0, width: 0, height: 0 }, isHiddenInput: hidden });
      }

      if (!hidden && bounds && bounds.width >= 2 && bounds.height >= 2) {
        if (tag === "table") hasHtmlTables = true;
        if (roleAttr === "grid" || roleAttr === "table" || roleAttr === "treegrid") hasAriaGrids = true;

        // Scrollable containers from DOMSnapshot overflow + clientRects/scrollRects (zero JS getComputedStyle!).
        if (
          !skipScrollables &&
          st &&
          (tag === "div" || tag === "section" || tag === "main" || roleAttr === "grid" || roleAttr === "table" || roleAttr === "region") &&
          bounds.width >= 180 &&
          bounds.height >= 80 &&
          bounds.y + bounds.height >= 0 &&
          bounds.y <= topVpH &&
          bounds.x + bounds.width >= 0 &&
          bounds.x <= topVpW
        ) {
          const cw = clientRect ? clientRect.width : bounds.width;
          const ch = clientRect ? clientRect.height : bounds.height;
          const sw = scrollRect ? scrollRect.width : 0;
          const sh = scrollRect ? scrollRect.height : 0;
          const canX = (st.overflowX === "auto" || st.overflowX === "scroll") && sw > cw + 24;
          const canY = (st.overflowY === "auto" || st.overflowY === "scroll") && sh > ch + 24;
          if (canX || canY) {
            const roleLabel = roleAttr || tag;
            const cx = Math.round(bounds.x + bounds.width / 2);
            const cy = Math.round(bounds.y + bounds.height / 2);
            const axes = [];
            if (canX) axes.push(`x=${Math.round(scrollRect?.left || 0)}/${Math.round(sw - cw)}`);
            if (canY) axes.push(`y=${Math.round(scrollRect?.top || 0)}/${Math.round(sh - ch)}`);
            scrollableCandidates.push({
              area: bounds.width * bounds.height + (canX ? 500000 : 0),
              desc: `${roleLabel}(${axes.join(",")}) at (${cx},${cy})`
            });
          }
        }

        // Top-layer / modal / cookie overlay candidates.
        const isDialog = roleAttr === "dialog" || attrs?.["aria-modal"] === "true" || (tag === "dialog" && meta.openAttr) || st?.overlay === "auto";
        const clsId = `${meta.className} ${meta.domId || ""}`.toLowerCase();
        const isCookieConsent = OVERLAY_COOKIE_REGEX.test(clsId);
        if ((isDialog || isCookieConsent) && bounds.width >= 200 && bounds.height >= 60 && bounds.width * bounds.height > 18000) {
          const isHeaderOrNav = bounds.height < 110 && bounds.y <= 10 && bounds.width > topVpW * 0.85 && !isDialog && !isCookieConsent;
          const isWorkspaceIframe = tag === "iframe" && bounds.width > topVpW * 0.5 && bounds.height > topVpH * 0.5;
          if (!isHeaderOrNav && !isWorkspaceIframe) {
            overlayCandidates.push({
              meta,
              nodeIdx: ni,
              docIdx,
              bounds,
              isDialog,
              isCookieConsent,
              isTopLayer: st?.overlay === "auto"
            });
          }
        }
      }
    }

    parsedDocs.push({
      docIdx,
      frameId: docFrameId,
      url: docUrl,
      title: docTitle,
      nodeCount,
      parentIndex,
      nodeTypes,
      nodeTags,
      nodeValues,
      nodeAttrs,
      backendNodeIds,
      inputChecked,
      excludedState,
      displayHiddenState,
      opacityHiddenState,
      nodeStyle,
      strings
    });

    if (docIdx === 0) {
      const scrollX = Math.round(scrollOffsetX);
      const scrollY = Math.round(scrollOffsetY);
      const scrollWidth = Math.round(Math.max((Number(doc.contentWidth) || 0) * invScale, topVpW));
      const scrollHeight = Math.round(Math.max((Number(doc.contentHeight) || 0) * invScale, topVpH));
      const scrollLocked = htmlOverflowY === "hidden" || bodyOverflowY === "hidden";
      mainMeta = {
        url: docUrl,
        title: docTitle,
        frameId: docFrameId,
        scrollX,
        scrollY,
        scrollWidth,
        scrollHeight,
        scrollLocked,
        canScrollDown: !scrollLocked && scrollY + topVpH < scrollHeight - 8,
        canScrollUp: !scrollLocked && scrollY > 4,
        canScrollRight: scrollX + topVpW < scrollWidth - 8,
        canScrollLeft: scrollX > 4
      };
    }
  }

  scrollableCandidates.sort((a, b) => b.area - a.area);
  const scrollableContainers = [];
  const seenScrollables = new Set();
  for (let i = 0; i < scrollableCandidates.length && scrollableContainers.length < 6; i++) {
    const desc = scrollableCandidates[i].desc;
    if (!seenScrollables.has(desc)) {
      seenScrollables.add(desc);
      scrollableContainers.push(desc);
    }
  }

  return {
    parsedDocs,
    domByBackendId,
    excludedBackendIds,
    childDocOffsetsByFrameId,
    iframeNodesWithoutContentDoc,
    mainMeta,
    scrollableContainers,
    overlayCandidates,
    fileInputNodes,
    hasHtmlTables,
    hasAriaGrids
  };
}

function rowsToMarkdownHost(rows, maxRows = 60, maxCols = 24) {
  if (!rows || rows.length === 0) return "";
  const cleanRows = rows
    .map((r) => r.slice(0, maxCols))
    .filter((r) => r.some((c) => c && c.trim().length > 0))
    .slice(0, maxRows);
  if (cleanRows.length < 2) return "";
  const colCount = Math.max(...cleanRows.map((r) => r.length));
  if (colCount < 2) return "";
  const norm = cleanRows.map((r) => {
    const out = r.slice();
    while (out.length < colCount) out.push("");
    return out;
  });
  const header = "| " + norm[0].map((c, i) => c || `Col ${i + 1}`).join(" | ") + " |";
  const sep = "| " + norm[0].map(() => "---").join(" | ") + " |";
  const body = norm.slice(1).map((r) => "| " + r.join(" | ") + " |");
  return [header, sep, ...body].join("\n");
}

function extractHtmlTablesFromParsedDocs(parsedDocs, maxChars = 5500) {
  const blocks = [];
  let totalLen = 0;
  for (let d = 0; d < parsedDocs.length && blocks.length < 4 && totalLen < maxChars; d++) {
    const pd = parsedDocs[d];
    const childrenByParent = new Map();
    for (let ni = 0; ni < pd.nodeCount; ni++) {
      if (pd.excludedState[ni] === 2) continue;
      const p = pd.parentIndex[ni];
      if (typeof p === "number" && p >= 0) {
        let list = childrenByParent.get(p);
        if (!list) {
          list = [];
          childrenByParent.set(p, list);
        }
        list.push(ni);
      }
    }

    const collectText = (rootIdx) => {
      const parts = [];
      const stack = [rootIdx];
      let guard = 0;
      while (stack.length > 0 && guard++ < 500) {
        const cur = stack.pop();
        if (pd.excludedState[cur] === 2 || pd.displayHiddenState[cur] === 2) continue;
        const tag = pd.nodeTags[cur];
        if (tag === "script" || tag === "style") continue;
        if (pd.nodeTypes[cur] === 3) {
          const txt = resolveSnapshotString(pd.strings, pd.nodeValues[cur]).replace(/\s+/g, " ").trim();
          if (txt) parts.push(txt);
        } else if (tag === "input" && (pd.nodeAttrs[cur]?.type === "checkbox" || pd.nodeAttrs[cur]?.type === "radio")) {
          parts.push(pd.inputChecked.has(cur) ? "[ON]" : "[OFF]");
        }
        const ch = childrenByParent.get(cur);
        if (ch) {
          for (let i = ch.length - 1; i >= 0; i--) stack.push(ch[i]);
        }
      }
      return parts.join(" ").replace(/\|/g, "/").trim().slice(0, 96);
    };

    for (let ni = 0; ni < pd.nodeCount && blocks.length < 4 && totalLen < maxChars; ni++) {
      if (pd.excludedState[ni] === 2 || pd.displayHiddenState[ni] === 2 || pd.opacityHiddenState[ni] === 2) continue;
      if (pd.nodeTags[ni] !== "table") continue;
      const rows = [];
      const trStack = [ni];
      while (trStack.length > 0 && rows.length < 60) {
        const cur = trStack.pop();
        if (cur !== ni && pd.nodeTags[cur] === "table") continue; // skip nested tables
        if (pd.nodeTags[cur] === "tr") {
          const cells = [];
          const cellKids = childrenByParent.get(cur) || [];
          for (let c = 0; c < cellKids.length; c++) {
            const ct = pd.nodeTags[cellKids[c]];
            if (ct === "td" || ct === "th") {
              cells.push(collectText(cellKids[c]));
            }
          }
          if (cells.length >= 2) rows.push(cells);
          continue;
        }
        const kids = childrenByParent.get(cur);
        if (kids) {
          for (let i = kids.length - 1; i >= 0; i--) trStack.push(kids[i]);
        }
      }
      const md = rowsToMarkdownHost(rows);
      if (md) {
        blocks.push(md);
        totalLen += md.length + 4;
      }
    }
  }
  return blocks.length > 0 ? blocks.join("\n\n").slice(0, maxChars) : null;
}

function extractAXProperties(axNode, excludedBackendIds) {
  const out = {
    focused: false,
    disabled: false,
    readonly: false,
    required: false,
    focusable: false,
    modal: false,
    selected: false,
    checked: null,
    expanded: null,
    pressed: null,
    url: null,
    level: null,
    valuetext: null,
    editable: null
  };
  const props = Array.isArray(axNode?.properties) ? axNode.properties : [];
  for (let i = 0; i < props.length; i++) {
    const p = props[i];
    if (!p || !p.name) continue;
    const valObj = p.value;
    // Scrub relatedNodes pointing into closed shadow roots / <usemac-tab-indicator>.
    if (Array.isArray(valObj?.relatedNodes) && excludedBackendIds.size > 0) {
      const kept = valObj.relatedNodes.filter((rn) => !excludedBackendIds.has(rn?.backendDOMNodeId));
      if (kept.length === 0 && (p.name === "labelledby" || p.name === "describedby")) continue;
    }
    const v = valObj?.value;
    switch (p.name) {
      case "focused": out.focused = v === true; break;
      case "disabled": out.disabled = v === true; break;
      case "readonly": out.readonly = v === true; break;
      case "required": out.required = v === true; break;
      case "focusable": out.focusable = v === true; break;
      case "modal": out.modal = v === true; break;
      case "selected": out.selected = v === true; break;
      case "checked":
        if (v != null && v !== "none") out.checked = String(v);
        break;
      case "expanded":
        if (typeof v === "boolean") out.expanded = v;
        break;
      case "pressed":
        if (v != null && v !== "none") out.pressed = String(v);
        break;
      case "url":
        if (typeof v === "string" && v) out.url = v;
        break;
      case "level":
        if (typeof v === "number") out.level = v;
        break;
      case "valuetext":
        if (typeof v === "string" && v) out.valuetext = v;
        break;
      case "editable":
        if (typeof v === "string" && v) out.editable = v;
        break;
      default:
        break;
    }
  }
  return out;
}

function isRectInViewportBounds(rect, vpW, vpH) {
  if (!rect) return true;
  return rect.y + rect.height > 0 && rect.y < vpH && rect.x + rect.width > 0 && rect.x < vpW;
}

function hasElementContentFilter(filter) {
  if (!filter || typeof filter !== "object") return false;
  return Boolean(
    (typeof filter.role === "string" && filter.role.trim() !== "") ||
    (typeof filter.text === "string" && filter.text.trim() !== "")
  );
}

function matchesCdpObservationFilter(mappedRole, axRole, domMeta, title, value, offscreen, filter) {
  if (!filter) return true;
  if (filter.viewportOnly === true && offscreen) return false;
  if (filter.role && !axRoleMatchesFilter(mappedRole, axRole, domMeta, filter.role)) return false;
  if (filter.text && String(filter.text).trim() !== "") {
    const needle = normalizeObserveMatchText(filter.text);
    const hayTitle = normalizeObserveMatchText(title || "");
    const hayVal = normalizeObserveMatchText(value || "");
    if (!hayTitle.includes(needle) && !hayVal.includes(needle)) return false;
  }
  return true;
}

function processAXTreeForFrame({
  axNodes,
  domByBackendId,
  excludedBackendIds,
  session,
  frameMeta,
  targetKey,
  frameId,
  cdpSessionId,
  topVpW,
  topVpH,
  filter,
  includeText,
  textCap,
  includeOffscreen = false,
  fileInputNodes,
  overlayCandidates,
  maxAxOut = 700
}) {
  const byId = new Map();
  const childSet = new Set();
  for (let i = 0; i < axNodes.length; i++) {
    const n = axNodes[i];
    if (n && n.nodeId != null) {
      byId.set(String(n.nodeId), n);
      if (Array.isArray(n.childIds)) {
        for (let c = 0; c < n.childIds.length; c++) childSet.add(String(n.childIds[c]));
      }
    }
  }

  const roots = [];
  for (let i = 0; i < axNodes.length; i++) {
    const n = axNodes[i];
    if (!n || n.nodeId == null) continue;
    const id = String(n.nodeId);
    const pid = n.parentId != null ? String(n.parentId) : null;
    if (!childSet.has(id) && (!pid || !byId.has(pid))) {
      roots.push(n);
    }
  }
  if (roots.length === 0 && axNodes.length > 0) roots.push(axNodes[0]);

  const inViewportElements = [];
  const offscreenElements = [];
  const compactAxNodes = [];
  const textChunks = [];
  const seenText = new Set();
  const seenBackendIds = new Set();
  const overlayBackendSet = new Set(
    (overlayCandidates || []).map((c) => c?.meta?.backendNodeId).filter((id) => id != null)
  );
  const overlayCandidateByBackend = new Map(
    (overlayCandidates || []).filter((c) => c?.meta?.backendNodeId != null).map((c) => [c.meta.backendNodeId, c])
  );
  const overlayInnerControls = new Map(); // overlayBackendId -> [{ el, domMeta, label, bounds }]

  let textLen = 0;
  let focusedElementId = null;
  let syntheticAxCounter = 0;
  const suppressAxNodes = hasElementContentFilter(filter);
  const visited = new Set();

  function walk(axNode, depth, parentOutId, activeOverlayBackendId) {
    if (!axNode || axNode.nodeId == null) return;
    const nid = String(axNode.nodeId);
    if (visited.has(nid)) return;
    visited.add(nid);

    const bId = typeof axNode.backendDOMNodeId === "number" && axNode.backendDOMNodeId > 0
      ? axNode.backendDOMNodeId
      : null;

    // Hard exclusion: closed Shadow DOM + <usemac-tab-indicator> subtree MUST NEVER appear anywhere.
    if (bId != null && excludedBackendIds.has(bId)) return;
    const domMeta = bId != null ? domByBackendId.get(bId) || null : null;
    if (domMeta && (domMeta.tag === "usemac-tab-indicator" || (domMeta.domId || "").toLowerCase() === "usemac-tab-indicator")) {
      return;
    }

    const axRole = axNode.role?.value || "";
    // Drop InlineTextBox leaves under StaticText.
    if (axRole === "InlineTextBox") return;

    // Hidden via DOMSnapshot (display:none, opacity:0 without overlay:"auto", visibility:hidden).
    const isFileInput = domMeta?.tag === "input" && domMeta?.type === "file";
    if (domMeta?.hidden && !isFileInput) {
      if (domMeta.displayHidden) return; // display:none suppresses entire subtree
      // For opacity:0 or visibility:hidden, recurse children in case a descendant has overlay:"auto" or visibility:"visible".
      const children = Array.isArray(axNode.childIds) ? axNode.childIds : [];
      for (let i = 0; i < children.length; i++) {
        const child = byId.get(String(children[i]));
        if (child) walk(child, depth, parentOutId, activeOverlayBackendId);
      }
      return;
    }

    // Strip ignored AX nodes, reparenting their children upward cleanly.
    if (axNode.ignored === true) {
      const children = Array.isArray(axNode.childIds) ? axNode.childIds : [];
      for (let i = 0; i < children.length; i++) {
        const child = byId.get(String(children[i]));
        if (child) walk(child, depth, parentOutId, activeOverlayBackendId);
      }
      return;
    }

    const nextOverlayId = (bId != null && overlayBackendSet.has(bId)) ? bId : activeOverlayBackendId;
    const props = extractAXProperties(axNode, excludedBackendIds);
    let bounds = domMeta?.bounds || null;
    // Fallback for display:contents interactive wrappers whose child carries the layout box.
    if ((!bounds || bounds.width < 2 || bounds.height < 2) && Array.isArray(axNode.childIds)) {
      for (let ci = 0; ci < axNode.childIds.length; ci++) {
        const ch = byId.get(String(axNode.childIds[ci]));
        const cbId = typeof ch?.backendDOMNodeId === "number" ? ch.backendDOMNodeId : null;
        const chMeta = cbId != null && !excludedBackendIds.has(cbId) ? domByBackendId.get(cbId) : null;
        if (chMeta && !chMeta.hidden && chMeta.bounds && chMeta.bounds.width >= 2 && chMeta.bounds.height >= 2) {
          bounds = chMeta.bounds;
          break;
        }
      }
    }
    const hasUsableBounds = Boolean(bounds && bounds.width >= 2 && bounds.height >= 2);
    const offscreen = bounds ? !isRectInViewportBounds(bounds, topVpW, topVpH) : false;

    const rawName =
      (typeof axNode.name?.value === "string" && axNode.name.value) ||
      domMeta?.ariaLabel ||
      domMeta?.placeholder ||
      domMeta?.titleAttr ||
      domMeta?.altAttr ||
      domMeta?.nameAttr ||
      "";
    const title = cleanObserveText(rawName, 140);
    const description = cleanObserveText(axNode.description?.value, 140);

    // Value + strict PII redaction for password & sensitive autocomplete inputs.
    const rawAxVal = axNode.value?.value;
    let value = null;
    const isSensitive = Boolean(domMeta?.isSensitiveInput || axRole.toLowerCase() === "password");
    if (isSensitive) {
      const hasVal = Boolean(
        (rawAxVal != null && String(rawAxVal) !== "") ||
        (domMeta?.inputValue != null && domMeta.inputValue !== "")
      );
      value = hasVal ? "••••" : null;
    } else if (domMeta?.tag === "input" && (domMeta.type === "checkbox" || domMeta.type === "radio")) {
      const isChecked = props.checked != null ? props.checked === "true" : domMeta.inputChecked;
      value = isChecked ? "checked=true" : "checked=false";
    } else if (isFileInput) {
      const parts = [];
      if (domMeta.accept) parts.push("accept=" + domMeta.accept);
      if (domMeta.multiple) parts.push("multiple=true");
      if (domMeta.hidden) parts.push("hidden=true");
      value = parts.length > 0 ? parts.join(";") : null;
    } else if (rawAxVal != null && String(rawAxVal) !== "") {
      value = cleanObserveText(String(rawAxVal), 200);
    } else if (domMeta?.inputValue != null && domMeta.inputValue !== "") {
      value = cleanObserveText(domMeta.inputValue, 200);
    } else if (domMeta?.textValue != null && domMeta.textValue !== "") {
      value = cleanObserveText(domMeta.textValue, 200);
    } else {
      const states = [];
      if (props.checked != null) states.push("checked=" + props.checked);
      if (props.selected) states.push("selected=true");
      if (props.expanded != null) states.push("expanded=" + props.expanded);
      if (props.valuetext) states.push("val=" + props.valuetext);
      if (states.length > 0) value = states.join(",");
    }

    const mappedRole = mapAxRoleToUseMacRole(axRole, domMeta);
    const enabled = !props.disabled && !domMeta?.disabledAttr;
    const focused = props.focused;

    let refId = null;
    if (
      mappedRole &&
      bId != null &&
      !seenBackendIds.has(bId) &&
      (hasUsableBounds || isFileInput)
    ) {
      const finalBounds = hasUsableBounds ? bounds : { x: 0, y: 0, width: 0, height: 0 };
      if (matchesCdpObservationFilter(mappedRole, axRole, domMeta, title, value, offscreen, filter)) {
        seenBackendIds.add(bId);
        refId = allocateStableBackendRef(session, targetKey, bId, frameId, cdpSessionId, finalBounds, frameMeta);
        if (focused) focusedElementId = refId;
        const elNode = {
          id: refId,
          backendNodeId: bId,
          role: mappedRole,
          title,
          value,
          roleDescription: domMeta?.roleAttr || domMeta?.tag || axRole.toLowerCase(),
          enabled,
          focused,
          frame: finalBounds,
          actions: mapUseMacActionsForRole(mappedRole)
        };
        if (offscreen) {
          elNode.offscreen = true;
          offscreenElements.push(elNode);
        } else {
          inViewportElements.push(elNode);
        }
        if (nextOverlayId != null && !offscreen) {
          let list = overlayInnerControls.get(nextOverlayId);
          if (!list) {
            list = [];
            overlayInnerControls.set(nextOverlayId, list);
          }
          list.push({ el: elNode, domMeta, label: title || "", bounds: finalBounds });
        }
      }
    }

    // Readable text collection from visible StaticText (zero JS innerText reflow!).
    if (includeText && axRole === "StaticText" && textLen < textCap && !isSensitive) {
      const txt = cleanObserveText(axNode.name?.value, 400);
      if (txt && !(txt.length === 1 && !/[0-9%]/.test(txt))) {
        if (!(seenText.has(txt) && txt.length < 40)) {
          seenText.add(txt);
          textChunks.push(txt);
          textLen += txt.length + 1;
        }
      }
    }

    // Emit compact AX node for Swift BrowserAXCompactor (skip empty presentation/none wrappers, offscreen nodes when culled,
    // and whenever a role/text element filter is active so unfiltered axOutline never overrides filtered elements).
    const allowOffscreenAx = includeOffscreen && filter?.viewportOnly !== true;
    const lowerRole = axRole.toLowerCase();
    const isPresentation = lowerRole === "none" || lowerRole === "presentation";
    let myOutId = parentOutId;
    let nextDepth = depth;
    const skipOffscreenAx = !allowOffscreenAx && offscreen && hasUsableBounds;
    if (!suppressAxNodes && !isPresentation && !skipOffscreenAx && compactAxNodes.length < maxAxOut) {
      const states = [];
      if (focused) states.push("focused");
      if (!enabled) states.push("disabled");
      if (props.readonly) states.push("readonly");
      if (props.required) states.push("required");
      if (props.checked === "true") states.push("checked");
      else if (props.checked === "mixed") states.push("mixed");
      if (props.expanded === true) states.push("expanded");
      else if (props.expanded === false) states.push("collapsed");
      if (props.selected) states.push("selected");
      if (props.modal) states.push("modal");
      if (offscreen) states.push("offscreen");

      const outId = refId || `${targetKey || "top"}:ax:${++syntheticAxCounter}`;
      const compactNode = {
        nodeId: outId,
        depth,
        role: axRole || "generic"
      };
      if (refId) {
        compactNode.id = refId;
        compactNode.refId = refId;
      }
      if (bId != null) compactNode.backendNodeId = bId;
      if (targetKey && targetKey !== "top") compactNode.targetId = targetKey;
      if (parentOutId != null) compactNode.parentId = parentOutId;
      if (title) compactNode.name = title;
      if (value != null) compactNode.value = value;
      if (description) compactNode.description = description;
      const nodeUrl = props.url || domMeta?.href || null;
      if (nodeUrl && !String(nodeUrl).startsWith("data:")) compactNode.url = String(nodeUrl).slice(0, 240);
      if (domMeta?.domId) compactNode.domId = domMeta.domId;
      if (domMeta?.tag) {
        compactNode.tag = domMeta.tag;
        compactNode.tagName = domMeta.tag;
      }
      if (states.length > 0) compactNode.states = states;
      if (focused) compactNode.focused = true;
      if (!enabled) {
        compactNode.enabled = false;
        compactNode.disabled = true;
      }
      if (props.readonly) compactNode.readonly = true;
      if (props.required) compactNode.required = true;
      if (props.checked != null) compactNode.checked = String(props.checked);
      if (props.expanded != null) compactNode.expanded = Boolean(props.expanded);
      if (props.selected) compactNode.selected = true;
      if (offscreen) compactNode.offscreen = true;
      if (hasUsableBounds) compactNode.frame = bounds;

      compactAxNodes.push(compactNode);
      myOutId = outId;
      nextDepth = depth + 1;
    }

    const children = Array.isArray(axNode.childIds) ? axNode.childIds : [];
    for (let i = 0; i < children.length; i++) {
      const child = byId.get(String(children[i]));
      if (child) walk(child, nextDepth, myOutId, nextOverlayId);
    }
  }

  for (let i = 0; i < roots.length; i++) {
    walk(roots[i], 0, null, null);
  }

  // Always expose hidden <input type="file"> controls even if omitted from AX tree.
  const fiList = Array.isArray(fileInputNodes) ? fileInputNodes : [];
  for (let i = 0; i < fiList.length && i < 16; i++) {
    const { meta, anchorRect, isHiddenInput } = fiList[i];
    if (!meta || meta.backendNodeId == null || seenBackendIds.has(meta.backendNodeId)) continue;
    const fiOffscreen = !isRectInViewportBounds(anchorRect, topVpW, topVpH);
    const fiTitle = cleanObserveText(meta.ariaLabel || meta.titleAttr || meta.nameAttr, 120) || "File upload input";
    const parts = [];
    if (meta.accept) parts.push("accept=" + meta.accept);
    if (meta.multiple) parts.push("multiple=true");
    if (isHiddenInput) parts.push("hidden=true");
    const fiVal = parts.length > 0 ? parts.join(";") : null;
    if (!matchesCdpObservationFilter("AXFileUpload", "file", meta, fiTitle, fiVal, fiOffscreen, filter)) continue;
    seenBackendIds.add(meta.backendNodeId);
    const refId = allocateStableBackendRef(session, targetKey, meta.backendNodeId, frameId, cdpSessionId, anchorRect, frameMeta);
    const elNode = {
      id: refId,
      backendNodeId: meta.backendNodeId,
      role: "AXFileUpload",
      title: fiTitle,
      value: fiVal,
      roleDescription: "input[type=file]",
      enabled: !meta.disabledAttr,
      focused: false,
      frame: anchorRect,
      actions: ["AXUploadFile"]
    };
    if (fiOffscreen) {
      elNode.offscreen = true;
      offscreenElements.push(elNode);
    } else {
      inViewportElements.push(elNode);
    }
  }

  // Resolve top blocking overlay if any overlay candidate exists.
  let blockingOverlay = null;
  let overlayHighConfidence = false;
  if (Array.isArray(overlayCandidates) && overlayCandidates.length > 0) {
    const sorted = overlayCandidates.slice().sort(
      (a, b) =>
        (b.isCookieConsent ? 2 : 0) - (a.isCookieConsent ? 2 : 0) ||
        (b.isTopLayer ? 2 : 0) - (a.isTopLayer ? 2 : 0) ||
        (b.isDialog ? 1 : 0) - (a.isDialog ? 1 : 0)
    );
    const top = sorted[0];
    const cr = top.bounds;
    const controls = overlayInnerControls.get(top.meta.backendNodeId) || [];
    const summaryText = cleanObserveText(
      top.meta.ariaLabel || controls.map((c) => c.label).filter(Boolean).join(" ") || top.meta.tag,
      140
    ) || "Modal/overlay covering viewport";
    const isCookieText = top.isCookieConsent || OVERLAY_COOKIE_TEXT_REGEX.test(summaryText.toLowerCase());
    let bestCtrl = null;
    let bestScore = -1;
    for (let i = 0; i < controls.length; i++) {
      const c = controls[i];
      const lbl = (c.label || "").trim();
      const cls = `${c.domMeta?.className || ""} ${c.domMeta?.domId || ""}`.toLowerCase();
      let score = 0;
      if (OVERLAY_DISMISS_REGEX.test(lbl)) score += 10;
      if (isCookieText && OVERLAY_ACCEPT_CONSENT_REGEX.test(lbl)) score += 11;
      if (/close|fechar|dismiss|cancel|decline|reject|deny|later/.test(cls) || /close|fechar|agora não|não obrigad|recusar|rejeitar|no thanks|not now|reject all/i.test(lbl)) score += 6;
      if (isCookieText && (/accept|allow|agree|consent|onetrust-accept/.test(cls) || /accept all|aceitar todos|allow all/i.test(lbl))) score += 7;
      if (score > bestScore) {
        bestScore = score;
        bestCtrl = c;
      }
    }
    const hasAction = Boolean(bestCtrl && bestScore >= 5);
    overlayHighConfidence = Boolean(hasAction && (isCookieText || bestScore >= 10));
    blockingOverlay = {
      summary: summaryText,
      closeElementId: hasAction ? bestCtrl.el.id : null,
      closeX: hasAction ? round1(bestCtrl.bounds.x + bestCtrl.bounds.width / 2) : null,
      closeY: hasAction ? round1(bestCtrl.bounds.y + bestCtrl.bounds.height / 2) : null,
      frame: cr,
      blocksScroll: cr.width >= topVpW * 0.7 && cr.height >= topVpH * 0.7
    };
  }

  return {
    inViewportElements,
    offscreenElements,
    compactAxNodes,
    readableText: textChunks.length > 0 ? textChunks.join("\n").slice(0, textCap) : null,
    focusedElementId,
    blockingOverlay,
    overlayHighConfidence
  };
}

function collectSameOriginFrameNodes(frameTree, mainFrameId, maxFrames = 14) {
  const frames = [];
  if (!frameTree || !Array.isArray(frameTree.childFrames)) return frames;
  const visited = new Set();
  if (mainFrameId) visited.add(mainFrameId);
  const queue = [...frameTree.childFrames];
  while (queue.length > 0 && frames.length < maxFrames) {
    const node = queue.shift();
    if (!node || !node.frame) continue;
    if (Array.isArray(node.childFrames)) {
      for (const ch of node.childFrames) queue.push(ch);
    }
    const f = node.frame;
    if (!f.id || visited.has(f.id)) continue;
    visited.add(f.id);
    if (f.url && (f.url.startsWith("chrome-extension://") || f.url.startsWith("devtools://"))) continue;
    frames.push(f);
  }
  return frames;
}

// Primary 2-Wave Native C++ CDP Observation Path:
// Wave 1 (parallel): Page.getFrameTree + DOMSnapshot.captureSnapshot (+ lazy Accessibility.enable once per session).
// Wave 2 (parallel across frames): Accessibility.getFullAXTree for main frame + child frames / OOPIFs (bounded deadlines).
// Returns null if DOMSnapshot or Accessibility is unsupported/empty so caller cleanly falls back to cached JS runtime.
async function observeTabViaCDPAX(tabId, optionsOrMax = {}, maybeOptions = null) {
  let options = {};
  if (typeof optionsOrMax === "number") {
    options = { ...(maybeOptions || {}), maxElements: optionsOrMax };
  } else if (optionsOrMax && typeof optionsOrMax === "object") {
    options = optionsOrMax;
  }

  if (options.preferCdpAx === false) return null;
  const filter = hasActiveFilter(options.filter) ? options.filter : null;
  // Arbitrary CSS selector filters require DOM el.matches(selector); fall back cleanly to JS path.
  if (filter?.selector) return null;

  const session = getOrCreateTabSession(tabId);
  ensureObserveSessionCaches(session);
  if (session._cdpAxUnavailable === true && options.preferCdpAx !== true) {
    return null;
  }

  if (typeof waitForAXQuiet === "function" && (options.waitForAXQuiet === true || session.navigating)) {
    await waitForAXQuiet(tabId, { postNav: Boolean(session.navigating), maxWaitMs: 750 }).catch(() => {});
  }

  const limit = clamp(Number(options.maxElements) || 280, 1, 600);
  const includeText = options.includeText === true;
  const includeTables = options.includeTables === true;
  const includeOffscreen = options.includeOffscreen === true;
  const skipScrollables = options.skipScrollables === true;
  const { width: curVpW, height: curVpH, scale: curVpScale } = effectiveViewport(session);
  const snapshotScale = Number(curVpScale) > 0 ? Number(curVpScale) : 1;

  // --- WAVE 1 (parallel): lazy Accessibility.enable + Page.getFrameTree + DOMSnapshot.captureSnapshot ---
  const [, frameTreeRes, snapshotRes] = await Promise.all([
    ensureAccessibilityDomain(tabId, session, null),
    sendCDP(tabId, "Page.getFrameTree", {}).catch(() => null),
    sendCDP(tabId, "DOMSnapshot.captureSnapshot", {
      computedStyles: CDP_SNAPSHOT_STYLES,
      includeDOMRects: true,
      includePaintOrder: false
    }).catch(() => null)
  ]);

  if (
    !snapshotRes ||
    !Array.isArray(snapshotRes.documents) ||
    snapshotRes.documents.length === 0 ||
    !Array.isArray(snapshotRes.strings)
  ) {
    if (options.preferCdpAx !== true) session._cdpAxUnavailable = true;
    return null;
  }

  const parsedMain = parseDOMSnapshotDocuments(snapshotRes, curVpW, curVpH, 0, 0, skipScrollables, snapshotScale);
  const frameTree = frameTreeRes?.frameTree || null;
  const mainFrameId = frameTree?.frame?.id || parsedMain.mainMeta?.frameId || null;

  const oopifTargets = Array.from(session.childTargets.values())
    .filter((t) => !(t.url && (t.url.startsWith("chrome-extension://") || t.url.startsWith("devtools://"))))
    .slice(0, 10);
  const oopifTargetIds = new Set(oopifTargets.map((t) => t.targetId).filter(Boolean));
  const sameOriginFrames = collectSameOriginFrameNodes(frameTree, mainFrameId, 14)
    .filter((f) => !oopifTargetIds.has(f.id) && parsedMain.childDocOffsetsByFrameId.has(f.id));

  // --- WAVE 2 (parallel across frames): Accessibility.getFullAXTree for main + same-origin + OOPIFs ---
  const mainAxPromise = sendCDP(
    tabId,
    "Accessibility.getFullAXTree",
    mainFrameId ? { frameId: mainFrameId } : {}
  ).catch(() => null);

  const sameOriginAxPromise = sameOriginFrames.length > 0
    ? Promise.all(
        sameOriginFrames.map((f) =>
          raceWithTimeout(
            sendCDP(tabId, "Accessibility.getFullAXTree", { frameId: f.id }),
            CDP_AX_FRAME_TIMEOUT_MS,
            null
          ).then((axRes) => ({ frame: f, axRes }))
        )
      )
    : Promise.resolve([]);

  const oopifWavePromise = oopifTargets.length > 0
    ? raceWithTimeout(
        Promise.all(
          oopifTargets.map((oopif) =>
            raceWithTimeout(
              (async () => {
                // Match OOPIF viewport offset from parent DOMSnapshot iframe bounds by URL, falling back to getFrameOwnerRect.
                let offset = null;
                if (oopif.url) {
                  const matched = parsedMain.iframeNodesWithoutContentDoc.find(
                    (n) => n.src && (n.src === oopif.url || oopif.url.startsWith(n.src) || n.src.startsWith(oopif.url))
                  );
                  if (matched?.bounds) {
                    offset = {
                      offsetX: matched.bounds.x,
                      offsetY: matched.bounds.y,
                      width: matched.bounds.width,
                      height: matched.bounds.height,
                      title: matched.title || oopif.title || ""
                    };
                  }
                }
                if (!offset) {
                  const rect = await getFrameOwnerRect(tabId, oopif.targetId, oopif.parentSessionId || null, oopif.url || "", false, null, {
                    session,
                    useRectCache: true,
                    loaderId: session.topLoaderId
                  }).catch(() => null);
                  if (!rect || !rect.visible || rect.width < 32 || rect.height < 20) return null;
                  offset = {
                    offsetX: rect.x,
                    offsetY: rect.y,
                    width: rect.width,
                    height: rect.height,
                    title: rect.title || oopif.title || ""
                  };
                }
                await ensureAccessibilityDomain(tabId, session, oopif.sessionId);
                const [oSnap, oAx] = await Promise.all([
                  sendCDP(tabId, "DOMSnapshot.captureSnapshot", {
                    computedStyles: CDP_SNAPSHOT_STYLES,
                    includeDOMRects: true,
                    includePaintOrder: false
                  }, oopif.sessionId).catch(() => null),
                  sendCDP(tabId, "Accessibility.getFullAXTree", {}, oopif.sessionId).catch(() => null)
                ]);
                if (!oSnap || !Array.isArray(oSnap.documents) || !oAx || !Array.isArray(oAx.nodes)) return null;
                return { oopif, offset, oSnap, oAx };
              })(),
              CDP_AX_FRAME_TIMEOUT_MS,
              null
            )
          )
        ),
        CDP_AX_OOPIF_TOTAL_TIMEOUT_MS,
        []
      )
    : Promise.resolve([]);

  const [mainAxRes, sameOriginResults, oopifResults] = await Promise.all([
    mainAxPromise,
    sameOriginAxPromise,
    oopifWavePromise
  ]);

  if (!mainAxRes || !Array.isArray(mainAxRes.nodes) || mainAxRes.nodes.length === 0) {
    if (options.preferCdpAx !== true) session._cdpAxUnavailable = true;
    return null;
  }

  const topFrameMeta = {
    sessionId: null,
    contextId: null,
    frameId: null,
    parentSessionId: null,
    offsetX: 0,
    offsetY: 0,
    width: curVpW,
    height: curVpH,
    url: parsedMain.mainMeta?.url || session.url || "",
    isOOPIF: false,
    hops: []
  };

  const mainProcessed = processAXTreeForFrame({
    axNodes: mainAxRes.nodes,
    domByBackendId: parsedMain.domByBackendId,
    excludedBackendIds: parsedMain.excludedBackendIds,
    session,
    frameMeta: topFrameMeta,
    targetKey: "top",
    frameId: mainFrameId,
    cdpSessionId: null,
    topVpW: curVpW,
    topVpH: curVpH,
    filter,
    includeText,
    textCap: 4400,
    includeOffscreen,
    fileInputNodes: parsedMain.fileInputNodes.filter((f) => f.meta.docIdx === 0),
    overlayCandidates: parsedMain.overlayCandidates.filter((c) => c.docIdx === 0)
  });

  const allInViewport = mainProcessed.inViewportElements.slice();
  const allOffscreen = mainProcessed.offscreenElements.slice();
  const allAxNodes = mainProcessed.compactAxNodes.slice();
  const textBlocks = mainProcessed.readableText ? [mainProcessed.readableText] : [];
  const mergedScrollables = parsedMain.scrollableContainers.slice();
  let focusedElementId = mainProcessed.focusedElementId;
  let mergedOverlay = mainProcessed.blockingOverlay;
  let overlayHighConfidence = mainProcessed.overlayHighConfidence;
  const discoveredChildFrames = [];

  // Process same-origin child frames (sharing parsedMain's DOMSnapshot documents!).
  for (let i = 0; i < sameOriginResults.length; i++) {
    const entry = sameOriginResults[i];
    if (!entry?.axRes || !Array.isArray(entry.axRes.nodes) || entry.axRes.nodes.length === 0) continue;
    const f = entry.frame;
    const info = parsedMain.childDocOffsetsByFrameId.get(f.id);
    if (!info) continue;
    const ctxKey = `top:${f.id}`;
    const cachedCtx = session.executionContexts.get(ctxKey) ?? session.isolatedWorldContexts?.get(ctxKey)?.contextId ?? null;
    const frameMeta = {
      sessionId: null,
      contextId: cachedCtx,
      frameId: f.id,
      parentSessionId: null,
      offsetX: info.offsetX,
      offsetY: info.offsetY,
      width: info.width,
      height: info.height,
      url: info.url || f.url || "",
      title: info.title || f.name || "",
      isOOPIF: false,
      hops: [{ frameId: f.id, parentSessionId: null, url: info.url || f.url || "" }]
    };
    discoveredChildFrames.push(frameMeta);

    const sub = processAXTreeForFrame({
      axNodes: entry.axRes.nodes,
      domByBackendId: parsedMain.domByBackendId,
      excludedBackendIds: parsedMain.excludedBackendIds,
      session,
      frameMeta,
      targetKey: `frame:${f.id}`,
      frameId: f.id,
      cdpSessionId: null,
      topVpW: curVpW,
      topVpH: curVpH,
      filter,
      includeText,
      textCap: 2800,
      includeOffscreen,
      fileInputNodes: parsedMain.fileInputNodes.filter((fi) => fi.meta.docIdx === info.docIdx),
      overlayCandidates: parsedMain.overlayCandidates.filter((c) => c.docIdx === info.docIdx),
      maxAxOut: Math.max(0, 900 - allAxNodes.length)
    });
    allInViewport.push(...sub.inViewportElements);
    allOffscreen.push(...sub.offscreenElements);
    allAxNodes.push(...sub.compactAxNodes);
    if (sub.focusedElementId && !focusedElementId) focusedElementId = sub.focusedElementId;
    if (sub.readableText && textBlocks.join("\n\n").length < 5600) {
      const label = frameMeta.title || frameMeta.url.slice(0, 48);
      textBlocks.push(label ? `[iframe: ${label}]\n${sub.readableText}` : `[iframe]\n${sub.readableText}`);
    }
    if (!mergedOverlay && sub.blockingOverlay) {
      mergedOverlay = sub.blockingOverlay;
      overlayHighConfidence = sub.overlayHighConfidence;
    }
  }

  // Process OOPIF child frames.
  const allParsedDocsForTables = parsedMain.parsedDocs.slice();
  let anyAriaGrids = parsedMain.hasAriaGrids;
  let anyHtmlTables = parsedMain.hasHtmlTables;

  for (let i = 0; i < (oopifResults || []).length; i++) {
    const item = oopifResults[i];
    if (!item) continue;
    const { oopif, offset, oSnap, oAx } = item;
    const parsedOopif = parseDOMSnapshotDocuments(oSnap, curVpW, curVpH, offset.offsetX, offset.offsetY, skipScrollables, snapshotScale);
    allParsedDocsForTables.push(...parsedOopif.parsedDocs);
    if (parsedOopif.hasHtmlTables) anyHtmlTables = true;
    if (parsedOopif.hasAriaGrids) anyAriaGrids = true;

    const frameMeta = {
      sessionId: oopif.sessionId,
      contextId: null,
      frameId: oopif.targetId,
      parentSessionId: oopif.parentSessionId || null,
      offsetX: offset.offsetX,
      offsetY: offset.offsetY,
      width: offset.width,
      height: offset.height,
      url: oopif.url || parsedOopif.mainMeta?.url || "",
      title: offset.title || parsedOopif.mainMeta?.title || "",
      isOOPIF: true,
      hops: [{ frameId: oopif.targetId, parentSessionId: oopif.parentSessionId || null, url: oopif.url || "" }]
    };
    discoveredChildFrames.push(frameMeta);

    const sub = processAXTreeForFrame({
      axNodes: oAx.nodes,
      domByBackendId: parsedOopif.domByBackendId,
      excludedBackendIds: parsedOopif.excludedBackendIds,
      session,
      frameMeta,
      targetKey: `oopif:${oopif.sessionId}`,
      frameId: oopif.targetId,
      cdpSessionId: oopif.sessionId,
      topVpW: curVpW,
      topVpH: curVpH,
      filter,
      includeText,
      textCap: 2800,
      includeOffscreen,
      fileInputNodes: parsedOopif.fileInputNodes,
      overlayCandidates: parsedOopif.overlayCandidates,
      maxAxOut: Math.max(0, 1000 - allAxNodes.length)
    });
    allInViewport.push(...sub.inViewportElements);
    allOffscreen.push(...sub.offscreenElements);
    allAxNodes.push(...sub.compactAxNodes);
    if (sub.focusedElementId && !focusedElementId) focusedElementId = sub.focusedElementId;
    if (sub.readableText && textBlocks.join("\n\n").length < 5600) {
      const label = frameMeta.title || frameMeta.url.slice(0, 48);
      textBlocks.push(label ? `[iframe: ${label}]\n${sub.readableText}` : `[iframe]\n${sub.readableText}`);
    }
    for (const sc of parsedOopif.scrollableContainers) {
      if (mergedScrollables.length < 8 && !mergedScrollables.includes(sc)) mergedScrollables.push(sc);
    }
    if (!mergedOverlay && sub.blockingOverlay) {
      mergedOverlay = sub.blockingOverlay;
      overlayHighConfidence = sub.overlayHighConfidence;
    }
  }

  discoveredChildFrames.sort((a, b) => (b.width * b.height) - (a.width * a.height));
  session.lastChildFrames = discoveredChildFrames;

  // Viewport-first ordering & offscreen culling (beats OpenAI!).
  const allowOffscreen = includeOffscreen && filter?.viewportOnly !== true;
  const hardCap = Math.min(600, Math.max(limit + 120, 360));
  const totalOffscreenCount = allOffscreen.length;
  const selectedElements = allowOffscreen
    ? allInViewport.concat(allOffscreen).slice(0, Math.min(limit, hardCap))
    : allInViewport.slice(0, Math.min(limit, hardCap));

  // Table extraction: pure DOMSnapshot for HTML <table>; optional cached-JS supplement for ARIA grids when needed.
  let tablesMarkdown = null;
  if (includeTables) {
    if (anyHtmlTables) {
      tablesMarkdown = extractHtmlTablesFromParsedDocs(allParsedDocsForTables, 5500);
    }
    if (anyAriaGrids && !tablesMarkdown) {
      const supp = await evalTablesOnlyWithCache(tabId, session).catch(() => null);
      if (supp) tablesMarkdown = supp;
    }
  }

  const fullReadableText = textBlocks.length > 0 ? textBlocks.join("\n\n").slice(0, 6000) : null;
  const mm = parsedMain.mainMeta || {};
  const pageState = {
    scrollX: mm.scrollX || 0,
    scrollY: mm.scrollY || 0,
    scrollHeight: mm.scrollHeight || curVpH,
    scrollWidth: mm.scrollWidth || curVpW,
    viewportWidth: curVpW,
    viewportHeight: curVpH,
    canScrollDown: Boolean(mm.canScrollDown),
    canScrollUp: Boolean(mm.canScrollUp),
    canScrollRight: Boolean(mm.canScrollRight),
    canScrollLeft: Boolean(mm.canScrollLeft),
    scrollLocked: Boolean(mm.scrollLocked),
    blockingOverlay: mergedOverlay,
    readableText: fullReadableText,
    tablesMarkdown,
    scrollableContainers: mergedScrollables
  };

  return {
    title: mm.title || "",
    url: mm.url || "",
    focusedElementId,
    elements: selectedElements,
    axNodes: hasElementContentFilter(filter) ? null : allAxNodes,
    offscreenCount: totalOffscreenCount,
    overlayHighConfidence,
    pageState,
    tablesUnchanged: false,
    textUnchanged: false,
    tablesSig: hashString(tablesMarkdown),
    textSig: hashString(fullReadableText),
    source: "cdp-ax"
  };
}

// ====================================================================================================
// PART 2: Cached __usemacDomRuntimeV1 JS Observer Fallback (install once per contextId, ~180B calls!)
// ====================================================================================================

let _cachedDomRuntimeInstallSource = null;

function buildDomRuntimeInstallExpression() {
  if (_cachedDomRuntimeInstallSource) return _cachedDomRuntimeInstallSource;
  _cachedDomRuntimeInstallSource = `(() => {
    if (globalThis.__usemacDomRuntimeV1 && globalThis.__usemacDomRuntimeV1.version === ${DOM_OBSERVER_RUNTIME_VERSION}) {
      return globalThis.__usemacDomRuntimeV1;
    }
    ${QUERY_DEEP_HELPER_JS}

    const INTERACTIVE_SELECTOR = 'a[href], button, input, textarea, select, [role="button"], [role="link"], [role="tab"], [role="checkbox"], [role="switch"], [role="radio"], [role="combobox"], [role="listbox"], [role="option"], [role="menuitem"], [role="menuitemcheckbox"], [role="menuitemradio"], [role="treeitem"], [role="slider"], [role="spinbutton"], [role="textbox"], [role="searchbox"], [contenteditable="true"], summary, h1, h2, h3';
    const SENSITIVE_AC = new Set(['cc-number','cc-csc','cc-exp','cc-exp-month','cc-exp-year','one-time-code','current-password','new-password']);
    const DISMISS_RE = /^(x|×|✕|✖|fechar|close|não|nao|agora não|agora nao|recusar|rejeitar|dispensar|cancelar|dismiss|no thanks|not now|reject|reject all|decline|skip)$/i;
    const ACCEPT_RE = /^(accept|accept all|allow all|agree|i agree|got it|ok|aceitar|aceitar todos|concordo|entendi)$/i;

    function fastHash(str) {
      if (!str) return null;
      let h = 0x811c9dc5;
      for (let i = 0; i < str.length; i++) {
        h ^= str.charCodeAt(i);
        h = Math.imul(h, 0x01000193);
      }
      return (h >>> 0).toString(16);
    }

    function isInsideIndicator(el) {
      let cur = el;
      while (cur) {
        if (isUsemacIndicatorEl(cur)) return true;
        cur = cur.parentElement;
      }
      return false;
    }

    function mapActions(role) {
      if (role === 'AXTextField') return ['AXConfirm', 'AXSetValue'];
      if (role === 'AXHeading') return [];
      if (role === 'AXFileUpload') return ['AXUploadFile'];
      return ['AXPress'];
    }

    function cleanText(str, maxLen = 140) {
      if (!str) return null;
      const s = String(str).replace(/\\s+/g, ' ').trim();
      if (!s) return null;
      return s.length > maxLen ? s.slice(0, maxLen) + '...' : s;
    }

    function isVisibleRect(el, rect) {
      if (!rect || rect.width < 2 || rect.height < 2) return false;
      const style = window.getComputedStyle(el);
      if (!style || style.display === 'none' || style.visibility === 'hidden' || parseFloat(style.opacity) === 0) {
        return false;
      }
      if (el.getClientRects && el.getClientRects().length === 0) return false;
      return true;
    }

    function formatCellText(cell) {
      if (!cell) return '';
      const parts = [];
      const sw = cell.querySelector('input[type="checkbox"], [role="switch"], [role="checkbox"]');
      if (sw) {
        const checked = sw.tagName === 'INPUT' ? sw.checked : sw.getAttribute('aria-checked') === 'true';
        const rawTxt = (cell.innerText || '').replace(/\\s+/g, ' ').trim();
        if (!rawTxt) return checked ? '[ON]' : '[OFF]';
        parts.push(checked ? '[ON]' : '[OFF]');
      }
      const txt = (cell.innerText || cell.getAttribute('aria-label') || '').replace(/\\s+/g, ' ').trim();
      if (txt) parts.push(txt);
      return parts.join(' ').replace(/\\|/g, '/').slice(0, 96);
    }

    function rowsToMarkdown(rows, maxRows = 60, maxCols = 24) {
      if (!rows || rows.length === 0) return '';
      const cleanRows = rows
        .map((r) => r.slice(0, maxCols))
        .filter((r) => r.some((c) => c && c.trim().length > 0))
        .slice(0, maxRows);
      if (cleanRows.length < 2) return '';
      const colCount = Math.max(...cleanRows.map((r) => r.length));
      if (colCount < 2) return '';
      const norm = cleanRows.map((r) => {
        const out = r.slice();
        while (out.length < colCount) out.push('');
        return out;
      });
      const header = '| ' + norm[0].map((c, i) => c || ('Col ' + (i + 1))).join(' | ') + ' |';
      const sep = '| ' + norm[0].map(() => '---').join(' | ') + ' |';
      const body = norm.slice(1).map((r) => '| ' + r.join(' | ') + ' |');
      return [header, sep, ...body].join('\\n');
    }

    function computeTablesSignature(roots) {
      const htmlTables = queryAllInRoots(roots, 'table');
      const grids = queryAllInRoots(roots, '[role="grid"], [role="table"], [role="treegrid"]');
      if (htmlTables.length === 0 && grids.length === 0) return null;
      const parts = [];
      for (let i = 0; i < htmlTables.length && i < 6; i++) {
        parts.push('T:' + (htmlTables[i].textContent || '').slice(0, 2000));
      }
      for (let i = 0; i < grids.length && i < 6; i++) {
        parts.push('G:' + (grids[i].textContent || '').slice(0, 2000));
      }
      return fastHash(parts.join('|'));
    }

    function extractTablesFromRoots(roots, maxChars = 5500) {
      const blocks = [];
      let totalLen = 0;

      const htmlTables = queryAllInRoots(roots, 'table');
      for (let t = 0; t < htmlTables.length && blocks.length < 4 && totalLen < maxChars; t++) {
        const table = htmlTables[t];
        const tr = table.getBoundingClientRect();
        if (!isVisibleRect(table, tr)) continue;
        const rows = [];
        const trNodes = table.querySelectorAll('tr');
        for (let i = 0; i < trNodes.length && rows.length < 60; i++) {
          const cells = Array.from(trNodes[i].querySelectorAll('th, td')).map(formatCellText);
          if (cells.length >= 2) rows.push(cells);
        }
        const md = rowsToMarkdown(rows);
        if (md) {
          blocks.push(md);
          totalLen += md.length + 4;
        }
      }

      const grids = queryAllInRoots(roots, '[role="grid"], [role="table"], [role="treegrid"]');
      for (let g = 0; g < grids.length && blocks.length < 4 && totalLen < maxChars; g++) {
        const grid = grids[g];
        const gr = grid.getBoundingClientRect();
        if (!isVisibleRect(grid, gr)) continue;
        const rowEls = grid.querySelectorAll('[role="row"]');
        if (rowEls.length < 2) continue;
        const rowBuckets = new Map();
        const rowOrder = [];
        for (let i = 0; i < rowEls.length && rowOrder.length < 80; i++) {
          const rowEl = rowEls[i];
          const rr = rowEl.getBoundingClientRect();
          if (!isVisibleRect(rowEl, rr)) continue;
          const cellEls = rowEl.querySelectorAll('[role="columnheader"], [role="rowheader"], [role="gridcell"], [role="cell"]');
          if (cellEls.length === 0) continue;
          const ariaIdx = rowEl.getAttribute('aria-rowindex');
          const key = ariaIdx ? ('idx:' + ariaIdx) : ('y:' + Math.round(rr.top / 4));
          if (!rowBuckets.has(key)) {
            rowBuckets.set(key, []);
            rowOrder.push(key);
          }
          const bucket = rowBuckets.get(key);
          for (let c = 0; c < cellEls.length; c++) {
            const cell = cellEls[c];
            const cr = cell.getBoundingClientRect();
            if (!isVisibleRect(cell, cr)) continue;
            bucket.push({ x: cr.left, text: formatCellText(cell) });
          }
        }
        const rows = rowOrder.map((k) => {
          const sorted = rowBuckets.get(k).sort((a, b) => a.x - b.x);
          return sorted.map((item) => item.text);
        });
        const md = rowsToMarkdown(rows);
        if (md) {
          blocks.push(md);
          totalLen += md.length + 4;
        }
      }

      return blocks.length > 0 ? blocks.join('\\n\\n').slice(0, maxChars) : null;
    }

    function computeTextSignature() {
      const root = document.querySelector('main, [role="main"]') || document.body;
      if (!root) return null;
      const tc = root.textContent || '';
      return fastHash(tc.length + ':' + tc.slice(0, 4096) + ':' + tc.slice(-1024));
    }

    function observe(opts) {
      const idBase = Number(opts.idBase) || 1;
      const limit = Number(opts.limit) || 280;
      const includeText = Boolean(opts.includeText);
      const includeTables = Boolean(opts.includeTables);
      const includeOffscreen = Boolean(opts.includeOffscreen);
      const filter = opts.filter && typeof opts.filter === 'object' ? opts.filter : null;
      const isTopFrame = opts.isTopFrame !== false;
      const offsetX = Number(opts.offsetX) || 0;
      const offsetY = Number(opts.offsetY) || 0;
      const topVpW = Number(opts.topVpW) || ${FALLBACK_VIEWPORT_WIDTH};
      const topVpH = Number(opts.topVpH) || ${FALLBACK_VIEWPORT_HEIGHT};
      const skipScrollables = Boolean(opts.skipScrollables);
      const skipOverlay = Boolean(opts.skipOverlay);
      const fastOverlayOnly = Boolean(opts.fastOverlayOnly);
      const prevTablesSig = opts.prevTablesSig || null;
      const prevTextSig = opts.prevTextSig || null;

      const reg = getUsemacRefRegistry(idBase);
      const roots = collectRoots(document);

      const rawVw = Number(window.innerWidth) || 0;
      const rawVh = Number(window.innerHeight) || 0;
      const vw = rawVw || Number(opts.curVpW) || ${FALLBACK_VIEWPORT_WIDTH};
      const vh = rawVh || Number(opts.curVpH) || ${FALLBACK_VIEWPORT_HEIGHT};
      const dpr = Number(window.devicePixelRatio) > 0 ? Number(window.devicePixelRatio) : 1;

      // Fast O(1) iframe detection so 0-iframe pages skip Page.getFrameTree completely!
      let hasIframes = false;
      if (isTopFrame) {
        try {
          if (typeof document.getElementsByTagName === 'function') {
            hasIframes = document.getElementsByTagName('iframe').length > 0 || document.getElementsByTagName('frame').length > 0;
          } else {
            hasIframes = Boolean(document.querySelector && document.querySelector('iframe, frame'));
          }
          if (!hasIframes && roots.length > 1) {
            for (let r = 1; r < roots.length; r++) {
              if (roots[r]?.querySelector && roots[r].querySelector('iframe, frame')) {
                hasIframes = true;
                break;
              }
            }
          }
        } catch (_) {}
      }

      // Pre-index <label for="..."> once across all roots.
      const labelMap = new Map();
      const labelNodes = queryAllInRoots(roots, 'label[for]');
      for (let i = 0; i < labelNodes.length; i++) {
        const lbl = labelNodes[i];
        const forId = lbl.getAttribute('for');
        if (forId && !labelMap.has(forId)) {
          const t = (lbl.innerText || lbl.textContent || '').replace(/\\s+/g, ' ').trim();
          if (t) labelMap.set(forId, t);
        }
      }

      const nodes = queryAllInRoots(roots, INTERACTIVE_SELECTOR);
      const activeEl = getDeepActiveElement();

      function isRectInViewport(rect) {
        const localVis = rect.bottom > 0 && rect.top < vh && rect.right > 0 && rect.left < vw;
        if (!localVis) return false;
        if (!isTopFrame) {
          const absLeft = rect.left + offsetX;
          const absTop = rect.top + offsetY;
          const absRight = absLeft + rect.width;
          const absBottom = absTop + rect.height;
          return absBottom > 0 && absTop < topVpH && absRight > 0 && absLeft < topVpW;
        }
        return true;
      }

      function matchesObservationFilter(el, role, title, value, offscreen) {
        if (!filter) return true;
        if (filter.viewportOnly === true && offscreen) return false;
        if (filter.role && !roleMatchesQuery(el, role, filter.role)) return false;
        if (filter.selector) {
          try {
            if (!el.matches || !el.matches(filter.selector)) return false;
          } catch (_) {
            return false;
          }
        }
        if (filter.text && String(filter.text).trim() !== '') {
          const needle = normalizeMatchText(filter.text);
          const hayTitle = normalizeMatchText(title || '');
          const hayVal = normalizeMatchText(value || '');
          if (!hayTitle.includes(needle) && !hayVal.includes(needle)) return false;
        }
        return true;
      }

      const seenElements = new Set();
      const inViewportDrafts = [];
      const offscreenDrafts = [];

      function collectElementDraft(el, forcedRole = null, forcedTitle = null, bypassFilter = false) {
        if (!el || seenElements.has(el)) return null;
        if (isInsideIndicator(el)) return null;
        if (el.style && el.style.display === 'none') return null;
        const rect = el.getBoundingClientRect();
        if (!isVisibleRect(el, rect)) return null;

        const role = forcedRole || mapElementRole(el);
        const tag = el.tagName.toLowerCase();
        const isFocused = activeEl === el;

        let labelFromFor = null;
        if (!forcedTitle && (tag === 'input' || tag === 'textarea' || tag === 'select') && el.id) {
          labelFromFor = labelMap.get(el.id) || null;
        }
        if (!forcedTitle && !labelFromFor && (tag === 'input' || tag === 'textarea' || tag === 'select') && el.closest) {
          const pLbl = el.closest('label');
          if (pLbl) labelFromFor = pLbl.innerText || pLbl.textContent || null;
        }
        let labelFromAriaBy = null;
        const ariaBy = el.getAttribute('aria-labelledby');
        if (!forcedTitle && ariaBy) {
          const parts = ariaBy.split(/\\s+/).map((rid) => document.getElementById(rid)?.innerText || '').filter(Boolean);
          if (parts.length > 0) labelFromAriaBy = parts.join(' ');
        }

        const title = forcedTitle || cleanText(
          el.getAttribute('aria-label') ||
          labelFromAriaBy ||
          el.innerText ||
          el.textContent ||
          labelFromFor ||
          el.getAttribute('placeholder') ||
          el.getAttribute('title') ||
          el.getAttribute('alt') ||
          el.getAttribute('name')
        );

        let value = null;
        if (tag === 'select') {
          const selectedOpt = el.options && el.selectedIndex >= 0 ? el.options[el.selectedIndex] : null;
          const optLabel = selectedOpt ? (selectedOpt.text || selectedOpt.value || '').trim() : (el.value || '');
          value = optLabel !== '' ? String(optLabel) : null;
        } else if (tag === 'input' || tag === 'textarea') {
          const acAttr = (el.getAttribute('autocomplete') || '').toLowerCase();
          const acTokens = acAttr ? acAttr.split(/\\s+/) : [];
          let isSensitiveAutocomplete = false;
          for (let k = 0; k < acTokens.length; k++) {
            if (SENSITIVE_AC.has(acTokens[k])) { isSensitiveAutocomplete = true; break; }
          }
          if (el.type === 'password' || isSensitiveAutocomplete) {
            value = el.value ? '••••' : null;
          } else if (el.type === 'checkbox' || el.type === 'radio') {
            value = el.checked ? 'checked=true' : 'checked=false';
          } else if (el.type === 'file') {
            const parts = [];
            if (el.files && el.files.length > 0) {
              parts.push('files=' + Array.from(el.files).map((f) => f.name).join(','));
            }
            if (el.accept) parts.push('accept=' + el.accept);
            if (el.multiple) parts.push('multiple=true');
            value = parts.length > 0 ? parts.join(';') : null;
          } else {
            value = el.value !== '' ? String(el.value) : null;
          }
        } else if (el.isContentEditable) {
          value = cleanText(el.innerText, 200);
        } else {
          const states = [];
          const ariaChecked = el.getAttribute('aria-checked');
          const ariaSelected = el.getAttribute('aria-selected');
          const ariaExpanded = el.getAttribute('aria-expanded');
          const ariaValueNow = el.getAttribute('aria-valuenow');
          if (ariaChecked != null) states.push('checked=' + ariaChecked);
          if (ariaSelected === 'true') states.push('selected=true');
          if (ariaExpanded != null) states.push('expanded=' + ariaExpanded);
          if (ariaValueNow != null) states.push('val=' + ariaValueNow);
          if (states.length > 0) value = states.join(',');
        }

        const offscreen = !isRectInViewport(rect);
        if (!bypassFilter && !matchesObservationFilter(el, role, title, value, offscreen)) {
          return null;
        }

        seenElements.add(el);
        const enabled = !el.disabled && el.getAttribute('aria-disabled') !== 'true';
        const draft = {
          el,
          id: lookupUsemacNodeId(el, reg),
          role,
          title,
          value,
          roleDescription: el.getAttribute('role') || tag,
          enabled,
          focused: isFocused,
          offscreen,
          frame: {
            x: Math.round((rect.left + offsetX) * 10) / 10,
            y: Math.round((rect.top + offsetY) * 10) / 10,
            width: Math.round(rect.width * 10) / 10,
            height: Math.round(rect.height * 10) / 10
          },
          actions: mapActions(role)
        };
        if (offscreen) offscreenDrafts.push(draft);
        else inViewportDrafts.push(draft);
        return draft;
      }

      // Bounded scan: caps BOTH collected visible nodes AND total node visits so hidden nodes never scan 20k elements.
      const maxScan = Math.max(limit * 4, 1200);
      const maxVisits = Math.max(limit * 8, 2400);
      for (let i = 0; i < nodes.length && i < maxVisits && (inViewportDrafts.length + offscreenDrafts.length) < maxScan; i++) {
        collectElementDraft(nodes[i]);
      }

      // Always expose <input type="file"> controls even when hidden behind styled upload buttons/dropzones.
      const fileInputDrafts = [];
      const fileInputs = queryAllInRoots(roots, 'input[type="file"]');
      for (let i = 0; i < fileInputs.length && fileInputDrafts.length < 16; i++) {
        const fi = fileInputs[i];
        if (seenElements.has(fi) || isInsideIndicator(fi)) continue;
        let labelText = fi.getAttribute('aria-label') || fi.getAttribute('title') || '';
        if (!labelText && fi.id) {
          labelText = labelMap.get(fi.id) || '';
        }
        if (!labelText && fi.closest) {
          const parentLbl = fi.closest('label');
          if (parentLbl) labelText = parentLbl.innerText || parentLbl.textContent || '';
        }
        let anchorRect = fi.getBoundingClientRect();
        const isHiddenInput = !isVisibleRect(fi, anchorRect);
        if (!labelText || isHiddenInput) {
          let ancestor = fi.parentElement;
          for (let depth = 0; depth < 3 && ancestor && ancestor !== document.body; depth++) {
            const ar = ancestor.getBoundingClientRect();
            if (isHiddenInput && ar.width >= 16 && ar.height >= 16) {
              anchorRect = ar;
            }
            if (!labelText) {
              const cand = (ancestor.innerText || ancestor.getAttribute('aria-label') || '').replace(/\\s+/g, ' ').trim();
              if (cand && cand.length <= 120) labelText = cand;
            }
            if (!isHiddenInput && labelText) break;
            ancestor = ancestor.parentElement;
          }
        }
        const metaParts = [];
        if (fi.files && fi.files.length > 0) {
          metaParts.push('files=' + Array.from(fi.files).map((f) => f.name).join(','));
        }
        if (fi.accept) metaParts.push('accept=' + fi.accept);
        if (fi.multiple) metaParts.push('multiple=true');
        if (isHiddenInput) metaParts.push('hidden=true');
        const fiTitle = cleanText(labelText, 120) || 'File upload input';
        const fiVal = metaParts.length > 0 ? metaParts.join(';') : null;
        const fiOffscreen = !isRectInViewport(anchorRect);
        if (!matchesObservationFilter(fi, 'AXFileUpload', fiTitle, fiVal, fiOffscreen)) continue;
        seenElements.add(fi);
        fileInputDrafts.push({
          el: fi,
          id: lookupUsemacNodeId(fi, reg),
          role: 'AXFileUpload',
          title: fiTitle,
          value: fiVal,
          roleDescription: 'input[type=file]',
          enabled: !fi.disabled,
          focused: activeEl === fi,
          offscreen: fiOffscreen,
          frame: {
            x: Math.round(((anchorRect.left || 0) + offsetX) * 10) / 10,
            y: Math.round(((anchorRect.top || 0) + offsetY) * 10) / 10,
            width: Math.round((anchorRect.width || 0) * 10) / 10,
            height: Math.round((anchorRect.height || 0) * 10) / 10
          },
          actions: ['AXUploadFile']
        });
      }

      const docEl = document.documentElement;
      const bodyEl = document.body;
      const scrollX = Math.round(window.scrollX || docEl?.scrollLeft || bodyEl?.scrollLeft || 0);
      const scrollY = Math.round(window.scrollY || docEl?.scrollTop || bodyEl?.scrollTop || 0);
      const scrollHeight = Math.round(Math.max(docEl?.scrollHeight || 0, bodyEl?.scrollHeight || 0, vh));
      const scrollWidth = Math.round(Math.max(docEl?.scrollWidth || 0, bodyEl?.scrollWidth || 0, vw));
      const htmlOverflow = docEl ? window.getComputedStyle(docEl).overflowY : '';
      const bodyOverflow = bodyEl ? window.getComputedStyle(bodyEl).overflowY : '';
      const scrollLocked = (htmlOverflow === 'hidden' || bodyOverflow === 'hidden');
      const canScrollDown = !scrollLocked && (scrollY + vh < scrollHeight - 8);
      const canScrollUp = !scrollLocked && (scrollY > 4);
      const canScrollRight = scrollX + vw < scrollWidth - 8;
      const canScrollLeft = scrollX > 4;

      function findScrollableContainers() {
        if (skipScrollables) return [];
        const found = [];
        const all = document.querySelectorAll('div, section, main, [role="grid"], [role="table"], [role="region"]');
        for (let i = 0; i < all.length && i < 600; i++) {
          const el = all[i];
          if (isUsemacIndicatorEl(el)) continue;
          const st = window.getComputedStyle(el);
          if (!st || st.display === 'none' || st.visibility === 'hidden') continue;
          const canX = (st.overflowX === 'auto' || st.overflowX === 'scroll') && el.scrollWidth > el.clientWidth + 24;
          const canY = (st.overflowY === 'auto' || st.overflowY === 'scroll') && el.scrollHeight > el.clientHeight + 24;
          if (!canX && !canY) continue;
          const r = el.getBoundingClientRect();
          if (r.width < 180 || r.height < 80) continue;
          if (r.bottom < 0 || r.top > vh || r.right < 0 || r.left > vw) continue;
          const role = el.getAttribute('role') || el.tagName.toLowerCase();
          const cx = Math.round(r.left + offsetX + r.width / 2);
          const cy = Math.round(r.top + offsetY + r.height / 2);
          const axes = [];
          if (canX) axes.push('x=' + Math.round(el.scrollLeft) + '/' + Math.round(el.scrollWidth - el.clientWidth));
          if (canY) axes.push('y=' + Math.round(el.scrollTop) + '/' + Math.round(el.scrollHeight - el.clientHeight));
          found.push({
            area: r.width * r.height + (canX ? 500000 : 0),
            desc: role + '(' + axes.join(',') + ') at (' + cx + ',' + cy + ')'
          });
        }
        found.sort((a, b) => b.area - a.area);
        const dedup = [];
        const seen = new Set();
        for (const item of found) {
          if (seen.has(item.desc)) continue;
          seen.add(item.desc);
          dedup.push(item.desc);
          if (dedup.length >= 6) break;
        }
        return dedup;
      }

      const scrollableContainers = findScrollableContainers();

      function detectBlockingOverlayReadOnly() {
        if (skipOverlay) return null;
        const candidates = [];
        const probePoints = [
          [vw * 0.5, vh * 0.5],
          [vw * 0.5, vh * 0.3],
          [vw * 0.5, vh * 0.25],
          [vw * 0.5, vh * 0.7],
          [vw * 0.5, vh * 0.9]
        ];
        const seen = new Set();

        function considerContainer(el) {
          let cur = el;
          while (cur && cur !== document.body && cur !== document.documentElement) {
            if (seen.has(cur) || isUsemacIndicatorEl(cur)) break;
            const st = window.getComputedStyle(cur);
            const pos = st?.position;
            const z = parseInt(st?.zIndex, 10);
            const isDialog = cur.getAttribute?.('role') === 'dialog' || cur.getAttribute?.('aria-modal') === 'true' || cur.tagName?.toLowerCase() === 'dialog';
            const clsId = (((cur.className && typeof cur.className === 'string' ? cur.className : '') + ' ' + (cur.id || '')).toLowerCase());
            const isCookieConsent = /cookie|consent|gdpr|onetrust|cookiebot|didomi|quantcast|privacy-banner|lgpd/.test(clsId);
            if (isDialog || isCookieConsent || ((pos === 'fixed' || pos === 'sticky') && (Number.isFinite(z) && z >= 10))) {
              const r = cur.getBoundingClientRect();
              const area = r.width * r.height;
              const isHeaderOrNav = (r.height < 110 && r.top <= 10 && r.width > vw * 0.85 && !isDialog && !isCookieConsent);
              const isWorkspaceIframe = cur.tagName?.toLowerCase() === 'iframe' && r.width > vw * 0.5 && r.height > vh * 0.5;
              if (!isHeaderOrNav && !isWorkspaceIframe && r.width >= 200 && r.height >= 60 && area > 18000 && st.display !== 'none' && st.visibility !== 'hidden' && parseFloat(st.opacity) > 0.05) {
                seen.add(cur);
                candidates.push({ el: cur, rect: r, z: Number.isFinite(z) ? z : 10, isDialog, isCookieConsent });
              }
            }
            cur = cur.parentElement;
          }
        }

        for (const [px, py] of probePoints) {
          const hit = document.elementFromPoint ? document.elementFromPoint(px, py) : null;
          if (hit) considerContainer(hit);
        }

        // Only run lightweight explicit dialog check when elementFromPoint found nothing and not in fastOverlayOnly mode.
        if (candidates.length === 0 && !fastOverlayOnly) {
          const explicitDialogs = queryAllInRoots(roots, '[role="dialog"], [aria-modal="true"], dialog[open]');
          for (let i = 0; i < explicitDialogs.length && i < 20; i++) {
            considerContainer(explicitDialogs[i]);
          }
        }

        if (candidates.length === 0) return null;
        candidates.sort((a, b) => (b.isCookieConsent ? 2 : 0) - (a.isCookieConsent ? 2 : 0) || (b.isDialog ? 1 : 0) - (a.isDialog ? 1 : 0) || b.z - a.z);
        const top = candidates[0];
        const container = top.el;
        const cr = top.rect;

        let summary = cleanText(container.innerText || container.getAttribute('aria-label') || container.tagName, 140);
        if (!summary && container.tagName?.toLowerCase() === 'iframe') {
          summary = 'Cross-origin iframe overlay (' + (container.src || 'iframe').slice(0, 60) + ')';
        }
        if (!summary) summary = 'Modal/overlay covering viewport';

        const containerTextLower = (summary || '').toLowerCase();
        const isCookieText = top.isCookieConsent || /cookie|consent|gdpr|privacy|privacidade|lgpd|we use cookies|usamos cookies/.test(containerTextLower);

        let closeEl = null;
        let closeRect = null;
        // Avoid nested querySelectorAll('*') via queryAllDeep when container has no shadow roots.
        const primaryBtns = roots.length > 1
          ? queryAllDeep(container, 'button, a, [role="button"]')
          : (container.querySelectorAll ? container.querySelectorAll('button, a, [role="button"]') : []);
        const innerCandidates = primaryBtns.length > 0
          ? primaryBtns
          : (container.querySelectorAll ? container.querySelectorAll('span, div, svg, i') : []);
        let bestScore = -1;

        for (let i = 0; i < innerCandidates.length && i < 120; i++) {
          const c = innerCandidates[i];
          const r = c.getBoundingClientRect();
          if (!isVisibleRect(c, r)) continue;
          if (r.width > 260 || r.height > 80) continue;
          const label = ((c.getAttribute('aria-label') || '') + ' ' + (c.getAttribute('title') || '') + ' ' + (c.innerText || '')).replace(/\\s+/g, ' ').trim();
          const cls = ((c.className && typeof c.className === 'string' ? c.className : '') + ' ' + (c.id || '')).toLowerCase();
          let score = 0;
          if (DISMISS_RE.test(label)) score += 10;
          if (isCookieText && ACCEPT_RE.test(label)) score += 11;
          if (/close|fechar|dismiss|cancel|decline|reject|deny|later/.test(cls) || /close|fechar|agora não|não obrigad|recusar|rejeitar|no thanks|not now|reject all/i.test(label)) score += 6;
          if (isCookieText && (/accept|allow|agree|consent|onetrust-accept/.test(cls) || /accept all|aceitar todos|allow all/i.test(label))) score += 7;
          const nearTopRight = (r.right >= cr.right - 64 && r.top <= cr.top + 64 && r.width <= 48 && r.height <= 48);
          if (nearTopRight) {
            const st = window.getComputedStyle(c);
            if (st.cursor === 'pointer' || c.tagName === 'BUTTON' || c.getAttribute('role') === 'button' || /^[x×✕✖]$/i.test(label)) {
              score += 5;
            }
          }
          if (score > bestScore) {
            bestScore = score;
            closeEl = c;
            closeRect = r;
          }
        }

        const hasAction = Boolean(closeEl && bestScore >= 5);
        return {
          summary,
          closeEl: hasAction ? closeEl : null,
          closeRect: hasAction ? closeRect : null,
          highConfidence: Boolean(hasAction && (isCookieText || bestScore >= 10)),
          frame: {
            x: Math.round((cr.left + offsetX) * 10) / 10,
            y: Math.round((cr.top + offsetY) * 10) / 10,
            width: Math.round(cr.width * 10) / 10,
            height: Math.round(cr.height * 10) / 10
          },
          blocksScroll: scrollLocked || (cr.width >= vw * 0.7 && cr.height >= vh * 0.7)
        };
      }

      function extractReadableText() {
        const textCap = isTopFrame ? 4400 : 2800;
        const primary = document.querySelectorAll('article p, main p, [role="main"] p');
        const source = primary.length >= 2 ? primary : document.querySelectorAll('p');
        const chunks = [];
        const seenText = new Set();
        let totalLen = 0;
        for (let i = 0; i < source.length && totalLen < textCap; i++) {
          const p = source[i];
          if (isInsideIndicator(p)) continue;
          const st = window.getComputedStyle(p);
          if (!st || st.display === 'none' || st.visibility === 'hidden') continue;
          const txt = (p.innerText || '').replace(/\\s+/g, ' ').trim();
          if (txt.length < 32) continue;
          if (seenText.has(txt)) continue;
          seenText.add(txt);
          chunks.push(txt);
          totalLen += txt.length + 2;
        }
        if (chunks.length >= 3 && totalLen >= 300) {
          return chunks.join('\\n\\n').slice(0, textCap);
        }

        const root = document.querySelector('main, [role="main"]') || document.body;
        if (!root) return chunks.length > 0 ? chunks.join('\\n\\n').slice(0, textCap) : null;
        const raw = (root.innerText || '');
        const lines = raw.split(/\\n+/).map((l) => l.replace(/\\s+/g, ' ').trim()).filter((l) => l.length > 0);
        const out = [];
        const seenLines = new Set();
        let outLen = 0;
        for (let i = 0; i < lines.length && outLen < textCap; i++) {
          const line = lines[i];
          if (line.length === 1 && !/[0-9%]/.test(line)) continue;
          if (seenLines.has(line) && line.length < 40) continue;
          seenLines.add(line);
          out.push(line);
          outLen += line.length + 1;
        }
        return out.length > 0 ? out.join('\\n').slice(0, textCap) : null;
      }

      // WebMCP discovery (navigator.modelContext / document.modelContext)
      let webMcpTools = null;
      if (isTopFrame) {
        try {
          const mc = (typeof navigator !== 'undefined' && navigator?.modelContext) || document?.modelContext || null;
          if (mc) {
            let rawTools = null;
            if (typeof mc.getTools === 'function') rawTools = mc.getTools();
            else if (typeof mc.listTools === 'function') rawTools = mc.listTools();
            else if (Array.isArray(mc.tools)) rawTools = mc.tools;
            else if (mc.tools && typeof mc.tools === 'object') rawTools = Object.keys(mc.tools);
            if (Array.isArray(rawTools)) {
              const names = rawTools
                .map((t) => (typeof t === 'string' ? t : (t?.name || t?.id || '')))
                .map((s) => String(s).trim())
                .filter(Boolean);
              if (names.length > 0) webMcpTools = Array.from(new Set(names)).slice(0, 50);
            }
          }
        } catch (_) {}
      }

      const overlayRaw = detectBlockingOverlayReadOnly();

      let tablesMarkdown = null;
      let tablesSig = null;
      let tablesUnchanged = false;
      if (includeTables) {
        tablesSig = computeTablesSignature(roots);
        if (prevTablesSig && tablesSig && prevTablesSig === tablesSig) {
          tablesUnchanged = true;
        } else if (tablesSig) {
          tablesMarkdown = extractTablesFromRoots(roots, 5500);
        }
      }

      let readableText = null;
      let textSig = null;
      let textUnchanged = false;
      if (includeText) {
        textSig = computeTextSignature();
        if (prevTextSig && textSig && prevTextSig === textSig) {
          textUnchanged = true;
        } else {
          readableText = extractReadableText();
        }
      }

      // Sort in-viewport first; respect includeOffscreen (default false) and report offscreenCount.
      const allowOffscreen = includeOffscreen && filter?.viewportOnly !== true;
      const offscreenCount = offscreenDrafts.length + fileInputDrafts.filter((d) => d.offscreen).length;
      const orderedDrafts = allowOffscreen
        ? inViewportDrafts.concat(offscreenDrafts).slice(0, limit)
        : inViewportDrafts.slice(0, limit);
      const visibleFileInputs = allowOffscreen ? fileInputDrafts : fileInputDrafts.filter((d) => !d.offscreen);
      const selectedDrafts = orderedDrafts.concat(visibleFileInputs);

      let overlayCloseDraft = null;
      if (overlayRaw?.closeEl) {
        overlayCloseDraft = selectedDrafts.find((d) => d.el === overlayRaw.closeEl) || null;
        if (!overlayCloseDraft) {
          const br = overlayRaw.closeRect;
          overlayCloseDraft = {
            el: overlayRaw.closeEl,
            id: lookupUsemacNodeId(overlayRaw.closeEl, reg),
            role: 'AXButton',
            title: cleanText(overlayRaw.closeEl.getAttribute('aria-label') || overlayRaw.closeEl.innerText || 'Close overlay', 40) || 'Close overlay',
            value: null,
            roleDescription: overlayRaw.closeEl.getAttribute('role') || overlayRaw.closeEl.tagName.toLowerCase(),
            enabled: !overlayRaw.closeEl.disabled,
            focused: activeEl === overlayRaw.closeEl,
            offscreen: false,
            frame: {
              x: Math.round((br.left + offsetX) * 10) / 10,
              y: Math.round((br.top + offsetY) * 10) / 10,
              width: Math.round(br.width * 10) / 10,
              height: Math.round(br.height * 10) / 10
            },
            actions: ['AXPress']
          };
          selectedDrafts.unshift(overlayCloseDraft);
        }
      }

      // --- PASS 2: PURE IN-MEMORY REGISTRY ASSIGNMENT (ZERO DOM setAttribute mutations!) ---
      const elements = [];
      let focusedElementId = null;
      for (let i = 0; i < selectedDrafts.length; i++) {
        const d = selectedDrafts[i];
        const id = d.id || assignUsemacNodeId(d.el, reg);
        d.id = id;
        if (d.focused) focusedElementId = id;
        const nodeObj = {
          id,
          role: d.role,
          title: d.title,
          value: d.value,
          roleDescription: d.roleDescription,
          enabled: d.enabled,
          focused: d.focused,
          frame: d.frame,
          actions: d.actions
        };
        if (d.offscreen) nodeObj.offscreen = true;
        elements.push(nodeObj);
      }

      let blockingOverlay = null;
      let overlayHighConfidence = false;
      if (overlayRaw) {
        let closeElementId = null;
        let closeX = null;
        let closeY = null;
        if (overlayCloseDraft && overlayRaw.closeRect) {
          closeElementId = overlayCloseDraft.id;
          closeX = Math.round((overlayRaw.closeRect.left + offsetX + overlayRaw.closeRect.width / 2) * 10) / 10;
          closeY = Math.round((overlayRaw.closeRect.top + offsetY + overlayRaw.closeRect.height / 2) * 10) / 10;
        }
        overlayHighConfidence = Boolean(overlayRaw.highConfidence);
        blockingOverlay = {
          summary: overlayRaw.summary,
          closeElementId,
          closeX,
          closeY,
          frame: overlayRaw.frame,
          blocksScroll: overlayRaw.blocksScroll
        };
      }

      const pageState = {
        scrollX,
        scrollY,
        scrollHeight,
        scrollWidth,
        viewportWidth: vw,
        viewportHeight: vh,
        canScrollDown,
        canScrollUp,
        canScrollRight,
        canScrollLeft,
        scrollLocked,
        blockingOverlay,
        readableText,
        tablesMarkdown,
        scrollableContainers
      };
      if (webMcpTools && webMcpTools.length > 0) {
        pageState.webMcpTools = webMcpTools;
      }

      return {
        title: document.title || '',
        url: window.location.href || '',
        hasFocus: typeof document.hasFocus === 'function' ? document.hasFocus() : false,
        hasIframes,
        viewportWidth: rawVw,
        viewportHeight: rawVh,
        devicePixelRatio: dpr,
        focusedElementId,
        elements,
        offscreenCount,
        overlayHighConfidence,
        tablesSig,
        tablesUnchanged,
        textSig,
        textUnchanged,
        pageState
      };
    }

    function extractTablesOnly() {
      const roots = collectRoots(document);
      return extractTablesFromRoots(roots, 5500);
    }

    globalThis.__usemacDomRuntimeV1 = {
      version: ${DOM_OBSERVER_RUNTIME_VERSION},
      observe,
      extractTablesOnly
    };
    return globalThis.__usemacDomRuntimeV1;
  })()`;
  return _cachedDomRuntimeInstallSource;
}

function normalizeFrameObserveOpts(raw = {}) {
  const opts = {
    idBase: Number(raw.idBase) || 1,
    limit: Number(raw.limit) || 280,
    includeText: Boolean(raw.includeText),
    includeTables: Boolean(raw.includeTables),
    includeOffscreen: Boolean(raw.includeOffscreen),
    curVpW: Number(raw.curVpW) || FALLBACK_VIEWPORT_WIDTH,
    curVpH: Number(raw.curVpH) || FALLBACK_VIEWPORT_HEIGHT,
    topVpW: Number(raw.topVpW) || FALLBACK_VIEWPORT_WIDTH,
    topVpH: Number(raw.topVpH) || FALLBACK_VIEWPORT_HEIGHT,
    isTopFrame: raw.isTopFrame !== false,
    offsetX: Number(raw.offsetX) || 0,
    offsetY: Number(raw.offsetY) || 0
  };
  if (raw.filter && typeof raw.filter === "object") opts.filter = raw.filter;
  if (raw.skipScrollables) opts.skipScrollables = true;
  if (raw.skipOverlay) opts.skipOverlay = true;
  if (raw.fastOverlayOnly) opts.fastOverlayOnly = true;
  if (raw.prevTablesSig) opts.prevTablesSig = raw.prevTablesSig;
  if (raw.prevTextSig) opts.prevTextSig = raw.prevTextSig;
  return opts;
}

function buildCachedObserveExpression(rawOpts = {}) {
  const optsJson = JSON.stringify(normalizeFrameObserveOpts(rawOpts));
  return `(globalThis.__usemacDomRuntimeV1?.version===${DOM_OBSERVER_RUNTIME_VERSION}?globalThis.__usemacDomRuntimeV1.observe(${optsJson}):{__usemacNeedInstall:true})`;
}

// Backwards-compatible standalone expression: installs __usemacDomRuntimeV1 once and runs observe(opts).
function buildFrameIndexExpression(rawOpts = {}) {
  const optsJson = JSON.stringify(normalizeFrameObserveOpts(rawOpts));
  return `(${buildDomRuntimeInstallExpression()}).observe(${optsJson})`;
}

async function evalFrameObserveWithCache(tabId, session, frameMeta, rawOpts) {
  ensureObserveSessionCaches(session);
  const docId = session.documentId || 1;
  const frameKey = frameMeta
    ? `${frameMeta.sessionId || "top"}:${frameMeta.frameId || "child"}:${frameMeta.contextId ?? "default"}`
    : "top:main:default";

  const isInstalled = session.domRuntimeInstalled.get(frameKey) === docId;
  const runEval = (expression) => {
    if (frameMeta) {
      return evalInFrame(tabId, frameMeta, expression, { returnByValue: true, awaitPromise: false });
    }
    return sendCDP(tabId, "Runtime.evaluate", {
      expression,
      returnByValue: true,
      awaitPromise: false
    });
  };

  if (isInstalled) {
    const fastRes = await runEval(buildCachedObserveExpression(rawOpts));
    if (fastRes?.exceptionDetails) {
      throw new Error(fastRes.exceptionDetails.text || "DOM observation failed.");
    }
    const val = fastRes?.result?.value;
    if (!val || val.__usemacNeedInstall !== true) {
      return fastRes;
    }
    // Runtime missing after navigation/context reload -> fall through to reinstall once.
    session.domRuntimeInstalled.delete(frameKey);
  }

  const installRes = await runEval(buildFrameIndexExpression(rawOpts));
  if (installRes?.exceptionDetails) {
    throw new Error(installRes.exceptionDetails.text || "DOM observation failed.");
  }
  if (installRes?.result?.value) {
    session.domRuntimeInstalled.set(frameKey, docId);
  }
  return installRes;
}

async function evalTablesOnlyWithCache(tabId, session) {
  ensureObserveSessionCaches(session);
  const docId = session.documentId || 1;
  const frameKey = "top:main:default";
  if (session.domRuntimeInstalled.get(frameKey) === docId) {
    const fast = await sendCDP(tabId, "Runtime.evaluate", {
      expression: `(globalThis.__usemacDomRuntimeV1?.version===${DOM_OBSERVER_RUNTIME_VERSION}?{ok:true,md:globalThis.__usemacDomRuntimeV1.extractTablesOnly()}:{__usemacNeedInstall:true})`,
      returnByValue: true
    }).catch(() => null);
    const val = fast?.result?.value;
    if (val && val.ok) return val.md || null;
    if (!val || val.__usemacNeedInstall !== true) return null;
  }
  const res = await sendCDP(tabId, "Runtime.evaluate", {
    expression: `(${buildDomRuntimeInstallExpression()}).extractTablesOnly()`,
    returnByValue: true
  }).catch(() => null);
  if (res?.result?.value != null) {
    session.domRuntimeInstalled.set(frameKey, docId);
    return res.result.value || null;
  }
  return null;
}

// ====================================================================================================
// PART 3: Unified observeTab (Primary 2-Wave CDP AX + Automatic Cached JS Fallback)
// ====================================================================================================

// Observes the page at its real size. viewportWidth/viewportHeight/deviceScaleFactor on the request are ignored
// for layout (UseMac never resizes a tab); for includeScreenshot, viewportWidth/viewportHeight act as a downscale box
// defaulting to 1280x800 (unless fullResolution: true).
async function observeTab(tabId, maxElements = 280, options = {}) {
  const start = performance.now();
  const rawMode = typeof options.observationMode === "string" ? options.observationMode.trim().toLowerCase() : null;
  const effectiveMode = rawMode || (options.returnDiffOnly === true ? "delta" : "full");
  if (effectiveMode === "none") {
    const session = state.tabSessions.get(tabId);
    const tab = session?.url ? { id: tabId, url: session.url, title: session.title || "" } : await refreshTabMeta(tabId);
    return { tab, screenshotBase64: null, screenshotWidth: null, screenshotHeight: null, snapshot: null, overlayHighConfidence: false };
  }

  const session = getOrCreateTabSession(tabId);
  ensureObserveSessionCaches(session);
  const limit = clamp(Number(maxElements) || 280, 1, 600);
  const prevSnap = session.lastSnapshot;

  // True fast-path for "interactive" and "delta" modes: never force includeText/includeTables true!
  const isInteractiveMode = effectiveMode === "interactive";
  const isDeltaMode = effectiveMode === "delta";
  const skipHeavyExtras = options.skipHeavyExtras === true;
  const includeText = (isInteractiveMode || (isDeltaMode && Boolean(prevSnap)))
    ? options.forceIncludeText === true
    : options.includeText !== false;
  const includeTables = (isInteractiveMode || (isDeltaMode && Boolean(prevSnap)))
    ? options.forceIncludeTables === true
    : options.includeTables !== false;
  const includeOffscreen = options.includeOffscreen === true;
  const filter = hasActiveFilter(options.filter) ? options.filter : null;
  const skipScrollables = skipHeavyExtras || isInteractiveMode || (isDeltaMode && Boolean(prevSnap));
  const skipOverlay = skipHeavyExtras;
  const fastOverlayOnly = isInteractiveMode || (isDeltaMode && Boolean(prevSnap));

  // Avoid redundant refreshLiveViewport CDP round-trip when session.liveViewport is already populated!
  if (!session.liveViewport) {
    await refreshLiveViewport(tabId, session);
  }
  let { width: curVpW, height: curVpH } = effectiveViewport(session);

  // 1) Primary Path: 2-Wave Native C++ CDP Observation (DOMSnapshot + Accessibility.getFullAXTree).
  let pageData = null;
  let mergedElements = [];
  let totalOffscreenCount = 0;
  let focusedElementId = null;
  let overlayHighConfidence = false;
  let axNodes = null;
  let tablesUnchangedFromDom = false;
  let textUnchangedFromDom = false;
  let latestTablesSig = null;
  let latestTextSig = null;

  const cdpAxResult = await observeTabViaCDPAX(tabId, {
    maxElements: limit,
    includeText,
    includeTables,
    includeOffscreen,
    filter,
    skipScrollables,
    preferCdpAx: options.preferCdpAx,
    waitForAXQuiet: options.waitForAXQuiet
  });

  if (cdpAxResult) {
    pageData = cdpAxResult;
    mergedElements = cdpAxResult.elements;
    totalOffscreenCount = Number(cdpAxResult.offscreenCount) || 0;
    focusedElementId = cdpAxResult.focusedElementId || null;
    overlayHighConfidence = Boolean(cdpAxResult.overlayHighConfidence);
    axNodes = Array.isArray(cdpAxResult.axNodes) && cdpAxResult.axNodes.length > 0 ? cdpAxResult.axNodes : null;
    latestTablesSig = cdpAxResult.tablesSig || null;
    latestTextSig = cdpAxResult.textSig || null;
  } else {
    // 2) Turbocharged Cached JS Fallback (__usemacDomRuntimeV1).
    const knownHasChildFrames = session.childTargets.size > 0 || (session.lastChildFrames && session.lastChildFrames.length > 0);
    const sameUrlHint = Boolean(prevSnap && prevSnap.url && session.url && prevSnap.url === session.url);
    const topOpts = {
      idBase: 1,
      limit,
      includeText,
      includeTables,
      includeOffscreen,
      filter,
      curVpW,
      curVpH,
      topVpW: curVpW,
      topVpH: curVpH,
      isTopFrame: true,
      offsetX: 0,
      offsetY: 0,
      skipScrollables,
      skipOverlay,
      fastOverlayOnly,
      prevTablesSig: effectiveMode === "auto" && sameUrlHint ? prevSnap?.tablesSig || null : null,
      prevTextSig: effectiveMode === "auto" && sameUrlHint ? prevSnap?.textSig || null : null
    };

    let evalResult;
    let childFrames = [];
    if (knownHasChildFrames) {
      [evalResult, childFrames] = await Promise.all([
        evalFrameObserveWithCache(tabId, session, null, topOpts),
        discoverChildFrames(tabId).catch(() => [])
      ]);
    } else {
      evalResult = await evalFrameObserveWithCache(tabId, session, null, topOpts);
      const topVal = evalResult?.result?.value;
      if (topVal && topVal.hasIframes === true) {
        childFrames = await discoverChildFrames(tabId, { topHasIframes: true }).catch(() => []);
      } else if (topVal && topVal.hasIframes === false) {
        // Zero iframes reported by top document and no OOPIFs: skip Page.getFrameTree completely!
        session.lastChildFrames = [];
        childFrames = [];
      } else if (session.childTargets.size > 0) {
        childFrames = await discoverChildFrames(tabId).catch(() => []);
      }
    }

    pageData = evalResult?.result?.value || {
      title: "",
      url: "",
      focusedElementId: null,
      elements: [],
      offscreenCount: 0,
      overlayHighConfidence: false,
      pageState: null
    };

    // Keep session.liveViewport fresh directly from observe's innerWidth/innerHeight without extra round-trips.
    if (
      Number(pageData.viewportWidth) >= MIN_USABLE_VIEWPORT &&
      Number(pageData.viewportHeight) >= MIN_USABLE_VIEWPORT
    ) {
      const prevScale = session.liveViewport?.scale || 1;
      const prevZoom = session.liveViewport?.zoom || 1;
      const measuredScale = Number(pageData.devicePixelRatio) > 0 ? Number(pageData.devicePixelRatio) : prevScale;
      session.liveViewport = {
        width: Math.round(pageData.viewportWidth),
        height: Math.round(pageData.viewportHeight),
        scale: measuredScale,
        zoom: prevZoom
      };
      curVpW = session.liveViewport.width;
      curVpH = session.liveViewport.height;
    }

    mergedElements = Array.isArray(pageData.elements) ? pageData.elements.slice() : [];
    totalOffscreenCount = Number(pageData.offscreenCount) || 0;
    focusedElementId = pageData.focusedElementId || null;
    tablesUnchangedFromDom = Boolean(pageData.tablesUnchanged);
    textUnchangedFromDom = Boolean(pageData.textUnchanged);
    latestTablesSig = pageData.tablesSig || null;
    latestTextSig = pageData.textSig || null;

    const topFrameMeta = {
      sessionId: null,
      contextId: null,
      frameId: null,
      parentSessionId: null,
      offsetX: 0,
      offsetY: 0,
      width: curVpW,
      height: curVpH,
      url: pageData.url || "",
      isOOPIF: false,
      hops: []
    };
    for (const el of mergedElements) {
      session.elementFrameMap.set(el.id, topFrameMeta);
    }

    const tableBlocks = pageData.pageState?.tablesMarkdown ? [pageData.pageState.tablesMarkdown] : [];
    const textBlocks = pageData.pageState?.readableText ? [pageData.pageState.readableText] : [];
    const mergedScrollables = Array.isArray(pageData.pageState?.scrollableContainers)
      ? pageData.pageState.scrollableContainers.slice()
      : [];
    let mergedOverlay = pageData.pageState?.blockingOverlay || null;
    overlayHighConfidence = Boolean(pageData.overlayHighConfidence);

    // Index all discovered child frames in parallel using cached __usemacDomRuntimeV1 & non-colliding ID ranges.
    const hardCap = Math.min(600, Math.max(limit + 120, 360));
    if (childFrames.length > 0 && mergedElements.length < hardCap) {
      const childOutputs = await Promise.all(
        childFrames.map(async (frameMeta) => {
          const isLargeWorkspaceFrame = frameMeta.width >= 300 && frameMeta.height >= 200;
          const frameBudget = isLargeWorkspaceFrame ? Math.min(200, hardCap) : 80;
          const slot = getFrameSlot(session, frameMeta.frameId);
          const idBase = slot * 10000 + 1;
          try {
            const childRes = await evalFrameObserveWithCache(tabId, session, frameMeta, {
              idBase,
              limit: frameBudget,
              includeText,
              includeTables,
              includeOffscreen,
              filter,
              curVpW: Math.round(frameMeta.width) || curVpW,
              curVpH: Math.round(frameMeta.height) || curVpH,
              topVpW: curVpW,
              topVpH: curVpH,
              isTopFrame: false,
              offsetX: frameMeta.offsetX,
              offsetY: frameMeta.offsetY,
              skipScrollables,
              skipOverlay,
              fastOverlayOnly
            });
            return { frameMeta, isLargeWorkspaceFrame, childData: childRes?.result?.value || null };
          } catch (_) {
            return { frameMeta, isLargeWorkspaceFrame, childData: null };
          }
        })
      );

      for (const { frameMeta, isLargeWorkspaceFrame, childData } of childOutputs) {
        if (!childData) continue;
        if (mergedElements.length >= hardCap) break;
        const remaining = hardCap - mergedElements.length;
        const childEls = (Array.isArray(childData.elements) ? childData.elements : []).slice(0, remaining);
        for (const el of childEls) {
          mergedElements.push(el);
          session.elementFrameMap.set(el.id, frameMeta);
        }
        totalOffscreenCount += Number(childData.offscreenCount) || 0;

        if (childData.focusedElementId && (!focusedElementId || childData.hasFocus)) {
          focusedElementId = childData.focusedElementId;
        }

        const cs = childData.pageState;
        if (cs) {
          if (cs.tablesMarkdown && tableBlocks.join("\n\n").length < 6200) {
            tableBlocks.push(cs.tablesMarkdown);
            tablesUnchangedFromDom = false;
          }
          if (cs.readableText && textBlocks.join("\n\n").length < 5600) {
            let frameLabel = frameMeta.title || childData.title || "";
            if (!frameLabel && frameMeta.url) {
              try {
                const u = new URL(frameMeta.url);
                frameLabel = u.host + (u.pathname && u.pathname !== "/" ? u.pathname.slice(0, 40) : "");
              } catch (_) {
                frameLabel = frameMeta.url.slice(0, 48);
              }
            }
            const header = frameLabel ? `[iframe: ${frameLabel}]` : "[iframe]";
            textBlocks.push(`${header}\n${cs.readableText}`);
            textUnchangedFromDom = false;
          }
          if (Array.isArray(cs.scrollableContainers)) {
            for (const sc of cs.scrollableContainers) {
              if (mergedScrollables.length < 8 && !mergedScrollables.includes(sc)) {
                mergedScrollables.push(sc);
              }
            }
          }
          if (!mergedOverlay && cs.blockingOverlay) {
            mergedOverlay = cs.blockingOverlay;
            overlayHighConfidence = Boolean(childData.overlayHighConfidence);
          }
          if (isLargeWorkspaceFrame && pageData.pageState) {
            if (cs.canScrollDown) pageData.pageState.canScrollDown = true;
            if (cs.canScrollUp) pageData.pageState.canScrollUp = true;
            if (cs.canScrollRight) pageData.pageState.canScrollRight = true;
            if (cs.canScrollLeft) pageData.pageState.canScrollLeft = true;
          }
        }
      }
    }

    // Stable sort: in-viewport elements first, offscreen elements second.
    mergedElements.sort((a, b) => (a.offscreen ? 1 : 0) - (b.offscreen ? 1 : 0));
    syncRefCounterFromElements(session, mergedElements);

    const fullTablesMarkdown = tableBlocks.length > 0 ? tableBlocks.join("\n\n").slice(0, 6500) : null;
    const fullReadableText = textBlocks.length > 0 ? textBlocks.join("\n\n").slice(0, 6000) : null;
    if (pageData.pageState) {
      pageData.pageState.tablesMarkdown = fullTablesMarkdown;
      pageData.pageState.readableText = fullReadableText;
      pageData.pageState.scrollableContainers = mergedScrollables;
      pageData.pageState.blockingOverlay = mergedOverlay;
    }
  }

  // Skip redundant chrome.tabs.get (refreshTabMeta) when observe already returned fresh URL & title.
  let tab = null;
  if (pageData.url) {
    session.url = pageData.url;
    if (pageData.title) session.title = pageData.title;
    tab = { id: tabId, url: pageData.url, title: pageData.title || session.title || "" };
  } else {
    tab = await refreshTabMeta(tabId);
  }

  const currentUrl = pageData.url || tab?.url || session.url || "";
  const diffInfo = prevSnap ? computeSnapshotDiff(prevSnap.elementsById, mergedElements) : null;
  const sameUrl = Boolean(prevSnap && prevSnap.url && prevSnap.url === currentUrl);
  const fullTablesMarkdown = pageData.pageState?.tablesMarkdown || null;
  const fullReadableText = pageData.pageState?.readableText || null;
  const tablesHash = tablesUnchangedFromDom ? prevSnap?.tablesHash || null : hashString(fullTablesMarkdown);
  const textHash = textUnchangedFromDom ? prevSnap?.textHash || null : hashString(fullReadableText);

  let useDiffOnly = false;
  if (prevSnap && diffInfo) {
    if (effectiveMode === "delta") {
      useDiffOnly = true;
    } else if (effectiveMode === "auto") {
      useDiffOnly = sameUrl && diffInfo.churn < 0.4;
    }
  }

  // Omit unchanged tables/readableText in delta or same-URL auto mode to slash token bloat.
  if (pageData.pageState && prevSnap && sameUrl && (useDiffOnly || effectiveMode === "auto")) {
    if (tablesUnchangedFromDom || (tablesHash && prevSnap.tablesHash === tablesHash)) {
      pageData.pageState.tablesMarkdown = null;
      pageData.pageState.tablesSummary = "unchanged";
    }
    if (textUnchangedFromDom || (textHash && prevSnap.textHash === textHash)) {
      pageData.pageState.readableText = null;
    }
  }

  // Update session baseline when not narrowed by a custom filter.
  if (!filter) {
    const nextMap = new Map();
    for (const el of mergedElements) nextMap.set(el.id, el);
    session.lastSnapshot = {
      url: currentUrl,
      elementsById: nextMap,
      tablesHash: includeTables ? tablesHash : (sameUrl ? prevSnap?.tablesHash ?? null : null),
      textHash: includeText ? textHash : (sameUrl ? prevSnap?.textHash ?? null : null),
      tablesSig: includeTables ? (latestTablesSig || (sameUrl ? prevSnap?.tablesSig ?? null : null)) : (sameUrl ? prevSnap?.tablesSig ?? null : null),
      textSig: includeText ? (latestTextSig || (sameUrl ? prevSnap?.textSig ?? null : null)) : (sameUrl ? prevSnap?.textSig ?? null : null),
      timestampMs: Date.now()
    };
  }

  // Avoid duplicating full element payloads inside snapshot.diff when full elements are already returned.
  let responseDiff = null;
  if (diffInfo) {
    if (useDiffOnly || options.includeDiff === true) {
      responseDiff = diffInfo.diff;
    } else if (effectiveMode === "auto") {
      // High-churn auto fallback returns full elements; keep compact summary + removedIds without duplicating all added/changed nodes.
      const d = diffInfo.diff;
      if (d.removedIds.length > 0) {
        responseDiff = { added: [], changed: [], removedIds: d.removedIds, summary: d.summary };
      } else if (d.added.length > 0 || d.changed.length > 0) {
        responseDiff = {
          added: d.added.length > 0 ? [d.added[0]] : [],
          changed: d.added.length === 0 && d.changed.length > 0 ? [d.changed[0]] : [],
          removedIds: [],
          summary: d.summary
        };
      } else {
        responseDiff = d;
      }
    }
  }

  const latencyMs = Math.round((performance.now() - start) * 100) / 100;
  const windowTitle = pageData.title || tab?.title || "";

  let screenshotBase64 = null;
  let screenshotWidth = null;
  let screenshotHeight = null;
  if (options.includeScreenshot) {
    try {
      const cap = await withTabIndicatorHidden(tabId, () => sendCDP(tabId, "Page.captureScreenshot", {
        format: "jpeg",
        quality: 82,
        fromSurface: true,
        optimizeForSpeed: true
      }));
      if (cap?.data) {
        const viewport = effectiveViewport(session);
        const pixelRatio = viewport.scale || 1;
        let shot = jpegShot(cap.data, {
          width: Math.round(viewport.width * pixelRatio),
          height: Math.round(viewport.height * pixelRatio)
        });
        const fitBox = screenshotBox(options);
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
        // This screenshot was taken with the tab indicator hidden, so it is clean for both preview and vision.
        emitPreviewFrameData(tabId, shot.data, { verifiedClean: true });
      }
    } catch (_) {}
  }

  const snapshot = {
    app: {
      pid: 0,
      name: `Chrome (${state.profileName})`,
      bundleId: browserBundleId(),
      isActive: false,
      isHidden: false,
      windowTitle,
      windowBounds: {
        x: 0,
        y: 0,
        width: curVpW,
        height: curVpH
      }
    },
    timestampMs: Date.now(),
    latencyMs,
    fromHotCache: false,
    focusedElementId,
    elements: useDiffOnly ? [] : mergedElements,
    diff: responseDiff,
    pageState: pageStateWithLastDialog(pageData.pageState || null, session)
  };
  if (totalOffscreenCount > 0) {
    snapshot.offscreenCount = totalOffscreenCount;
  }
  if (axNodes) {
    snapshot.axNodes = axNodes;
  }

  return {
    tab,
    screenshotBase64,
    screenshotWidth,
    screenshotHeight,
    overlayHighConfidence,
    snapshot
  };
}

function pageStateWithLastDialog(pageState, session) {
  if (!session.lastDialog) return pageState;
  if (!pageState) {
    const { width, height } = effectiveViewport(session);
    pageState = {
      scrollX: 0, scrollY: 0, scrollHeight: 0,
      viewportWidth: width, viewportHeight: height,
      canScrollDown: false, canScrollUp: false, scrollLocked: false
    };
  }
  return { ...pageState, lastDialog: session.lastDialog };
}
