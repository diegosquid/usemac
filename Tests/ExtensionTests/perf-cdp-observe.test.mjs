import test from "node:test";
import assert from "node:assert/strict";
import vm from "node:vm";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox } = require("./support/background-sandbox.cjs");

const TAB = 77;
let reqSeq = 0;
const nextId = () => `cdp-obs-${++reqSeq}`;

// Helper to build realistic Chromium DOMSnapshot.captureSnapshot payloads with string table deduplication.
function createDOMSnapshotBuilder() {
  const strings = [""];
  const strMap = new Map([["", 0]]);
  const intern = (s) => {
    const val = String(s ?? "");
    if (strMap.has(val)) return strMap.get(val);
    const idx = strings.length;
    strings.push(val);
    strMap.set(val, idx);
    return idx;
  };
  const documents = [];

  function addDocument({ url = "https://example.com/", title = "Demo", frameId = "main-frame", scrollOffsetX = 0, scrollOffsetY = 0, contentWidth = 1280, contentHeight = 2000 } = {}) {
    const parentIndex = [];
    const nodeType = [];
    const nodeName = [];
    const nodeValue = [];
    const backendNodeId = [];
    const attributes = [];
    const shadowRootType = { index: [], value: [] };
    const inputValue = { index: [], value: [] };
    const textValue = { index: [], value: [] };
    const inputChecked = { index: [] };
    const isClickable = { index: [] };
    const contentDocumentIndex = { index: [], value: [] };

    const layoutNodeIndex = [];
    const layoutStyles = [];
    const layoutBounds = [];
    const layoutClientRects = [];
    const layoutScrollRects = [];

    const doc = {
      documentURL: intern(url),
      title: intern(title),
      frameId: intern(frameId),
      scrollOffsetX,
      scrollOffsetY,
      contentWidth,
      contentHeight,
      nodes: {
        parentIndex,
        nodeType,
        nodeName,
        nodeValue,
        backendNodeId,
        attributes,
        shadowRootType,
        inputValue,
        textValue,
        inputChecked,
        isClickable,
        contentDocumentIndex
      },
      layout: {
        nodeIndex: layoutNodeIndex,
        styles: layoutStyles,
        bounds: layoutBounds,
        clientRects: layoutClientRects,
        scrollRects: layoutScrollRects
      }
    };
    const docIdx = documents.length;
    documents.push(doc);

    function addNode({
      parent = -1,
      type = 1,
      name = "DIV",
      value = "",
      backendId = 0,
      attrs = null,
      shadowType = null,
      inputVal = null,
      textVal = null,
      checked = false,
      clickable = false,
      contentDocIdx = null,
      bounds = null,
      styles = null,
      clientRect = null,
      scrollRect = null
    } = {}) {
      const idx = parentIndex.length;
      parentIndex.push(parent);
      nodeType.push(type);
      nodeName.push(intern(name));
      nodeValue.push(intern(value));
      backendNodeId.push(backendId);

      const flatAttrs = [];
      if (attrs) {
        for (const [k, v] of Object.entries(attrs)) {
          flatAttrs.push(intern(k), intern(v));
        }
      }
      attributes.push(flatAttrs);

      if (shadowType != null) {
        shadowRootType.index.push(idx);
        shadowRootType.value.push(intern(shadowType));
      }
      if (inputVal != null) {
        inputValue.index.push(idx);
        inputValue.value.push(intern(inputVal));
      }
      if (textVal != null) {
        textValue.index.push(idx);
        textValue.value.push(intern(textVal));
      }
      if (checked) inputChecked.index.push(idx);
      if (clickable) isClickable.index.push(idx);
      if (contentDocIdx != null) {
        contentDocumentIndex.index.push(idx);
        contentDocumentIndex.value.push(contentDocIdx);
      }

      if (bounds || styles || clientRect || scrollRect) {
        const s = styles || {};
        layoutNodeIndex.push(idx);
        layoutStyles.push([
          intern(s.opacity ?? "1"),
          intern(s.overlay ?? "none"),
          intern(s.visibility ?? "visible"),
          intern(s.display ?? "block"),
          intern(s.cursor ?? "auto"),
          intern(s.overflowX ?? "visible"),
          intern(s.overflowY ?? "visible")
        ]);
        layoutBounds.push(bounds || [0, 0, 0, 0]);
        layoutClientRects.push(clientRect || [0, 0, bounds ? bounds[2] : 0, bounds ? bounds[3] : 0]);
        layoutScrollRects.push(scrollRect || [0, 0, bounds ? bounds[2] : 0, bounds ? bounds[3] : 0]);
      }
      return idx;
    }

    return { docIdx, addNode };
  }

  return {
    addDocument,
    build: () => ({ documents, strings })
  };
}

function axNode(nodeId, role, opts = {}) {
  const props = [];
  if (opts.focused) props.push({ name: "focused", value: { type: "boolean", value: true } });
  if (opts.disabled) props.push({ name: "disabled", value: { type: "boolean", value: true } });
  if (opts.checked != null) props.push({ name: "checked", value: { type: "tristate", value: opts.checked } });
  if (opts.expanded != null) props.push({ name: "expanded", value: { type: "boolean", value: opts.expanded } });
  if (opts.url) props.push({ name: "url", value: { type: "string", value: opts.url } });
  if (opts.modal) props.push({ name: "modal", value: { type: "boolean", value: true } });
  if (opts.labelledby) {
    props.push({
      name: "labelledby",
      value: { type: "nodeList", relatedNodes: opts.labelledby.map((id) => ({ backendDOMNodeId: id })) }
    });
  }
  return {
    nodeId: String(nodeId),
    ignored: Boolean(opts.ignored),
    role: { type: "role", value: role },
    ...(opts.name != null ? { name: { type: "computedString", value: opts.name } } : {}),
    ...(opts.value != null ? { value: { type: "string", value: opts.value } } : {}),
    ...(opts.description != null ? { description: { type: "computedString", value: opts.description } } : {}),
    ...(opts.backendDOMNodeId != null ? { backendDOMNodeId: opts.backendDOMNodeId } : {}),
    ...(opts.parentId != null ? { parentId: String(opts.parentId) } : {}),
    childIds: (opts.childIds || []).map(String),
    properties: props
  };
}

// --- 1. 2-Wave CDP Observation: closed shadow stripping, <usemac-tab-indicator> exclusion, opacity:0 + overlay:auto, PII, scrollables ---

test("2-wave CDP AX observation strips closed shadow roots & <usemac-tab-indicator>, respects opacity:0 vs overlay:auto, redacts PII, and uses zero page JS", async (t) => {
  const b = createDOMSnapshotBuilder();
  const doc = b.addDocument({
    url: "https://app.example.com/secure",
    title: "Secure App",
    frameId: "main-f1",
    contentWidth: 1280,
    contentHeight: 2400
  });

  const html = doc.addNode({ name: "HTML", backendId: 1, bounds: [0, 0, 1280, 2400] });
  const body = doc.addNode({ parent: html, name: "BODY", backendId: 2, bounds: [0, 0, 1280, 2400] });

  // 1) <usemac-tab-indicator> with closed shadow root containing Stop button & text -> MUST NEVER APPEAR
  const indHost = doc.addNode({ parent: html, name: "USEMAC-TAB-INDICATOR", backendId: 10, bounds: [0, 0, 1280, 40], styles: { overlay: "auto" } });
  const indShadow = doc.addNode({ parent: indHost, type: 11, name: "#document-fragment", backendId: 11, shadowType: "closed" });
  doc.addNode({ parent: indShadow, name: "BUTTON", backendId: 12, attrs: { class: "stop" }, bounds: [700, 10, 60, 24] });

  // 2) Generic closed shadow root component -> MUST BE STRIPPED
  const closedHost = doc.addNode({ parent: body, name: "X-WIDGET", backendId: 20, bounds: [10, 10, 200, 40] });
  const closedRoot = doc.addNode({ parent: closedHost, type: 11, name: "#document-fragment", backendId: 21, shadowType: "closed" });
  doc.addNode({ parent: closedRoot, name: "BUTTON", backendId: 22, bounds: [20, 15, 80, 24] });

  // 3) Element with id="usemac-tab-indicator" -> MUST BE STRIPPED
  doc.addNode({ parent: body, name: "BUTTON", backendId: 25, attrs: { id: "usemac-tab-indicator" }, bounds: [20, 50, 90, 24] });

  // 4) opacity:0 ancestor containing BOTH a hidden ghost button AND a top-layer overlay:"auto" dialog with visible Confirm button!
  const fadedWrap = doc.addNode({ parent: body, name: "DIV", backendId: 30, bounds: [0, 100, 600, 300], styles: { opacity: "0" } });
  doc.addNode({ parent: fadedWrap, name: "BUTTON", backendId: 31, bounds: [20, 120, 100, 30], styles: { opacity: "1" } });
  const topDialog = doc.addNode({
    parent: fadedWrap,
    name: "DIALOG",
    backendId: 32,
    attrs: { open: "", role: "dialog", "aria-modal": "true" },
    bounds: [300, 200, 400, 220],
    styles: { opacity: "1", overlay: "auto" }
  });
  doc.addNode({ parent: topDialog, name: "BUTTON", backendId: 33, bounds: [450, 340, 100, 32], styles: { opacity: "1" } });

  // 5) display:none subtree -> filtered out
  const noneWrap = doc.addNode({ parent: body, name: "DIV", backendId: 40, bounds: [0, 0, 0, 0], styles: { display: "none" } });
  doc.addNode({ parent: noneWrap, name: "BUTTON", backendId: 41, bounds: [10, 10, 80, 30] });

  // 6) visibility:hidden parent with hidden child AND visibility:visible override child
  const visWrap = doc.addNode({ parent: body, name: "DIV", backendId: 45, bounds: [10, 250, 300, 60], styles: { visibility: "hidden" } });
  doc.addNode({ parent: visWrap, name: "BUTTON", backendId: 46, bounds: [15, 255, 80, 28], styles: { visibility: "hidden" } });
  doc.addNode({ parent: visWrap, name: "BUTTON", backendId: 47, bounds: [110, 255, 110, 28], styles: { visibility: "visible" } });

  // 7) Password & OTP PII inputs -> MUST redact to "••••"
  doc.addNode({
    parent: body,
    name: "INPUT",
    backendId: 50,
    attrs: { id: "pwd", type: "password", placeholder: "Password" },
    inputVal: "SuperSecret123",
    bounds: [20, 350, 220, 32]
  });
  doc.addNode({
    parent: body,
    name: "INPUT",
    backendId: 51,
    attrs: { id: "otp", type: "text", autocomplete: "one-time-code", placeholder: "2FA Code" },
    inputVal: "987654",
    bounds: [20, 395, 220, 32]
  });

  // 8) Scrollable container via DOMSnapshot overflow-y:auto + scrollRects > clientRects
  doc.addNode({
    parent: body,
    name: "DIV",
    backendId: 60,
    attrs: { role: "region" },
    bounds: [50, 450, 500, 250],
    clientRect: [0, 0, 500, 250],
    scrollRect: [0, 40, 500, 900],
    styles: { overflowY: "auto" }
  });

  // 9) Normal visible button inside an ignored AX wrapper + StaticText with InlineTextBox leaf
  doc.addNode({ parent: body, name: "BUTTON", backendId: 70, attrs: { id: "submit-btn" }, bounds: [20, 100, 120, 36] });
  doc.addNode({ parent: body, name: "P", backendId: 71, bounds: [20, 50, 400, 24] });

  const snapshotPayload = b.build();

  const axPayload = {
    nodes: [
      axNode("1", "RootWebArea", { name: "Secure App", backendDOMNodeId: 1, childIds: ["2", "10", "20", "25", "30", "40", "45", "50", "51", "70w", "71"] }),
      axNode("2", "generic", { ignored: true, backendDOMNodeId: 2, parentId: "1", childIds: [] }),
      // Indicator & closed shadow nodes present in raw AX tree -> must be completely stripped
      axNode("10", "generic", { backendDOMNodeId: 10, parentId: "1", childIds: ["12", "13"] }),
      axNode("12", "button", { name: "Stop", backendDOMNodeId: 12, parentId: "10" }),
      axNode("13", "StaticText", { name: "Claude is controlling this tab", backendDOMNodeId: 11, parentId: "10" }),
      axNode("20", "generic", { backendDOMNodeId: 20, parentId: "1", childIds: ["22"] }),
      axNode("22", "button", { name: "Closed Shadow Secret", backendDOMNodeId: 22, parentId: "20" }),
      axNode("25", "button", { name: "Indicator By Id", backendDOMNodeId: 25, parentId: "1" }),
      // opacity:0 wrapper -> ghost button stripped, top-layer overlay:auto dialog + Confirm preserved
      axNode("30", "generic", { backendDOMNodeId: 30, parentId: "1", childIds: ["31", "32"] }),
      axNode("31", "button", { name: "Ghost Opacity Zero", backendDOMNodeId: 31, parentId: "30" }),
      axNode("32", "dialog", { name: "Confirm Modal", modal: true, backendDOMNodeId: 32, parentId: "30", childIds: ["33"] }),
      axNode("33", "button", { name: "Confirm", backendDOMNodeId: 33, parentId: "32" }),
      // display:none
      axNode("40", "generic", { backendDOMNodeId: 40, parentId: "1", childIds: ["41"] }),
      axNode("41", "button", { name: "Display None Btn", backendDOMNodeId: 41, parentId: "40" }),
      // visibility:hidden + visible override
      axNode("45", "generic", { backendDOMNodeId: 45, parentId: "1", childIds: ["46", "47"] }),
      axNode("46", "button", { name: "Hidden Vis Btn", backendDOMNodeId: 46, parentId: "45" }),
      axNode("47", "button", { name: "Visible Override Btn", backendDOMNodeId: 47, parentId: "45" }),
      // PII inputs
      axNode("50", "textbox", { name: "Password", value: "SuperSecret123", backendDOMNodeId: 50, parentId: "1" }),
      axNode("51", "textbox", { name: "2FA Code", value: "987654", backendDOMNodeId: 51, parentId: "1" }),
      // Ignored wrapper reparenting child button upward
      axNode("70w", "generic", { ignored: true, parentId: "1", childIds: ["70"] }),
      axNode("70", "button", { name: "Save Settings", focused: true, backendDOMNodeId: 70, parentId: "70w", labelledby: [12] }),
      // StaticText + InlineTextBox leaf (InlineTextBox must be dropped)
      axNode("71", "StaticText", { name: "Welcome back to Secure App", backendDOMNodeId: 71, parentId: "1", childIds: ["72"] }),
      axNode("72", "InlineTextBox", { name: "Welcome back to Secure App", parentId: "71" })
    ]
  };

  let capturedSnapshotParams = null;
  let capturedAxParams = null;
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example.com/secure", title: "Secure App", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("window.innerWidth, height: window.innerHeight")) {
        return { result: { value: { width: 1280, height: 800, scale: 1 } } };
      }
      if (method === "Page.getFrameTree") {
        return { frameTree: { frame: { id: "main-f1", loaderId: "loader-1", url: "https://app.example.com/secure" } } };
      }
      if (method === "DOMSnapshot.captureSnapshot") {
        capturedSnapshotParams = params;
        return snapshotPayload;
      }
      if (method === "Accessibility.getFullAXTree") {
        capturedAxParams = params;
        return axPayload;
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  const { response } = await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB });
  assert.equal(response.ok, true, JSON.stringify(response.error));

  // Verify exact CDP Wave 1 & Wave 2 parameters and ZERO Emulation.setDeviceMetricsOverride.
  assert.deepEqual(Array.from(capturedSnapshotParams.computedStyles), [
    "opacity", "overlay", "visibility", "display", "cursor", "overflow-x", "overflow-y"
  ]);
  assert.equal(capturedSnapshotParams.includeDOMRects, true);
  assert.equal(capturedSnapshotParams.includePaintOrder, false);
  assert.deepEqual(JSON.parse(JSON.stringify(capturedAxParams)), { frameId: "main-f1" });

  const cdpCalls = sb.callsTo("debugger.sendCommand").filter((c) => c.args[0] === TAB);
  assert.ok(!cdpCalls.some((c) => c.args[1] === "Emulation.setDeviceMetricsOverride"), "never calls setDeviceMetricsOverride");
  // Only Runtime.evaluate allowed is attach's viewport probe; ZERO DOM-walk Runtime.evaluate!
  const domWalkEvals = cdpCalls.filter(
    (c) => c.args[1] === "Runtime.evaluate" && String(c.args[2]?.expression || "").includes("__usemacDomRuntimeV1")
  );
  assert.equal(domWalkEvals.length, 0, "zero JS DOM-walk Runtime.evaluate on CDP AX path");

  const snap = response.snapshot;
  const titles = snap.elements.map((e) => e.title);
  // Excluded items MUST NOT appear anywhere!
  for (const forbidden of ["Stop", "Closed Shadow Secret", "Indicator By Id", "Ghost Opacity Zero", "Display None Btn", "Hidden Vis Btn"]) {
    assert.ok(!titles.includes(forbidden), `forbidden element "${forbidden}" must be excluded`);
  }
  const serializedSnap = JSON.stringify(snap);
  assert.ok(!serializedSnap.includes("usemac-tab-indicator"), "no mention of usemac-tab-indicator");
  assert.ok(!serializedSnap.includes("Claude is controlling"), "closed shadow text excluded from readableText/axNodes");
  assert.ok(!serializedSnap.includes("SuperSecret123"), "password plaintext never leaked");
  assert.ok(!serializedSnap.includes("987654"), "OTP plaintext never leaked");

  // Visible items MUST appear!
  assert.ok(titles.includes("Confirm"), "top-layer overlay:auto dialog button escapes opacity:0");
  assert.ok(titles.includes("Visible Override Btn"), "visibility:visible descendant inside visibility:hidden parent preserved");
  assert.ok(titles.includes("Save Settings"), "child of ignored AX node reparented and preserved");

  // Password & OTP redaction + additive backendNodeId
  const pwdEl = snap.elements.find((e) => e.title === "Password");
  const otpEl = snap.elements.find((e) => e.title === "2FA Code");
  const saveEl = snap.elements.find((e) => e.title === "Save Settings");
  assert.equal(pwdEl.value, "••••");
  assert.equal(pwdEl.backendNodeId, 50);
  assert.equal(otpEl.value, "••••");
  assert.equal(otpEl.backendNodeId, 51);
  assert.equal(saveEl.backendNodeId, 70);
  assert.equal(snap.focusedElementId, saveEl.id);

  // Scrollable containers detected purely from DOMSnapshot without JS getComputedStyle!
  assert.ok(
    snap.pageState.scrollableContainers.some((s) => s.includes("region(y=40/650)")),
    `expected scrollable container from DOMSnapshot, got ${JSON.stringify(snap.pageState.scrollableContainers)}`
  );

  // Compact axNodes emitted for Swift BrowserAXCompactor: no InlineTextBox, no ignored nodes, no closed shadow!
  assert.ok(Array.isArray(snap.axNodes) && snap.axNodes.length > 0, "compact axNodes attached");
  assert.ok(!snap.axNodes.some((n) => n.role === "InlineTextBox"), "InlineTextBox leaves dropped");
  assert.ok(!snap.axNodes.some((n) => n.name === "Stop" || n.name === "Closed Shadow Secret"), "closed shadow stripped from axNodes");
  const axSave = snap.axNodes.find((n) => n.backendNodeId === 70);
  assert.equal(axSave.depth, 1, "ignored wrapper reparented Save Settings directly under RootWebArea (depth 1)");

  // Readable text populated directly from StaticText without page JS!
  assert.match(snap.pageState.readableText, /Welcome back to Secure App/);
});

// --- 2. Viewport-First Ordering, Offscreen Culling, Stable (targetId, backendNodeId) Refs, Lazy Accessibility.enable ---

test("CDP AX path orders viewport-first, culls offscreen with offscreenCount, keeps stable backendNodeId refs across turns, and enables Accessibility once", async (t) => {
  let turn = 1;
  function buildState() {
    const b = createDOMSnapshotBuilder();
    const doc = b.addDocument({
      url: "https://app.example.com/feed",
      title: "Feed",
      frameId: "f-main",
      scrollOffsetY: 500,
      contentHeight: 3000
    });
    const html = doc.addNode({ name: "HTML", backendId: 1, bounds: [0, 0, 1280, 3000] });
    const body = doc.addNode({ parent: html, name: "BODY", backendId: 2, bounds: [0, 0, 1280, 3000] });

    // Offscreen ABOVE viewport (doc y=100, scrollY=500 -> viewport y=-400)
    doc.addNode({ parent: body, name: "BUTTON", backendId: 101, bounds: [20, 100, 120, 32] });
    // New button inserted BEFORE existing button on turn 2!
    if (turn >= 2) {
      doc.addNode({ parent: body, name: "BUTTON", backendId: 104, bounds: [20, 520, 120, 32] });
    }
    // In viewport (doc y=600, scrollY=500 -> viewport y=100)
    doc.addNode({ parent: body, name: "BUTTON", backendId: 102, bounds: [20, 600, 120, 32] });
    // Offscreen BELOW viewport (doc y=2200, scrollY=500 -> viewport y=1700)
    doc.addNode({ parent: body, name: "BUTTON", backendId: 103, bounds: [20, 2200, 140, 32] });

    const childIds = turn >= 2 ? ["101", "104", "102", "103"] : ["101", "102", "103"];
    const nodes = [
      axNode("1", "RootWebArea", { name: "Feed", backendDOMNodeId: 1, childIds }),
      axNode("101", "button", { name: "Top Header Action", backendDOMNodeId: 101, parentId: "1" }),
      ...(turn >= 2 ? [axNode("104", "button", { name: "Inserted Live Action", backendDOMNodeId: 104, parentId: "1" })] : []),
      axNode("102", "button", { name: "Primary CTA", backendDOMNodeId: 102, parentId: "1" }),
      axNode("103", "button", { name: "Footer Load More", backendDOMNodeId: 103, parentId: "1" })
    ];
    return { snap: b.build(), ax: { nodes } };
  }

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example.com/feed", title: "Feed", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("window.innerWidth, height: window.innerHeight")) {
        return { result: { value: { width: 1280, height: 800, scale: 1 } } };
      }
      if (method === "Page.getFrameTree") return { frameTree: { frame: { id: "f-main", loaderId: "L1" } } };
      if (method === "DOMSnapshot.captureSnapshot") return buildState().snap;
      if (method === "Accessibility.getFullAXTree") return buildState().ax;
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  // Turn 1: default includeOffscreen=false -> only 1 in-viewport element, offscreenCount=2
  const r1 = (await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB })).response;
  assert.equal(r1.ok, true);
  assert.equal(r1.snapshot.elements.length, 1);
  assert.equal(r1.snapshot.elements[0].title, "Primary CTA");
  assert.equal(r1.snapshot.elements[0].frame.y, 100, "scrollOffsetY subtracted to produce viewport coordinate");
  assert.equal(r1.snapshot.offscreenCount, 2);
  const ctaRef1 = r1.snapshot.elements[0].id;
  assert.equal(ctaRef1, "@b2", "monotonic ref assigned during walk (101=@b1 offscreen, 102=@b2 in-viewport)");

  // Verify session.elementBackendNodes mapping stored for fast action targeting!
  const storedNode = JSON.parse(sb.eval(`JSON.stringify(state.tabSessions.get(${TAB}).elementBackendNodes.get(${JSON.stringify(ctaRef1)}))`));
  assert.equal(storedNode.backendNodeId, 102);
  assert.equal(storedNode.frameId, "f-main");
  assert.equal(storedNode.targetId, "top");

  // Turn 2: insert new button BEFORE Primary CTA -> Primary CTA MUST keep exact same @b2 ref!
  turn = 2;
  const r2 = (await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB, includeOffscreen: true })).response;
  assert.equal(r2.ok, true);
  assert.equal(r2.snapshot.elements.length, 4);
  // Viewport-first ordering: first 2 in-viewport (offscreen undefined), last 2 offscreen (offscreen: true)!
  assert.equal(r2.snapshot.elements[0].title, "Inserted Live Action");
  assert.equal(r2.snapshot.elements[0].offscreen, undefined);
  assert.equal(r2.snapshot.elements[1].title, "Primary CTA");
  assert.equal(r2.snapshot.elements[1].id, ctaRef1, "unchanged backendNodeId kept exact ref across DOM insertion");
  assert.equal(r2.snapshot.elements[1].offscreen, undefined);
  assert.equal(r2.snapshot.elements[2].offscreen, true);
  assert.equal(r2.snapshot.elements[3].offscreen, true);

  // Lazy Accessibility.enable called ONCE per session, NOT on turn 2!
  const axEnables = sb.callsTo("debugger.sendCommand").filter((c) => c.args[0] === TAB && c.args[1] === "Accessibility.enable");
  assert.equal(axEnables.length, 1, "Accessibility.enable sent only once per session");

  // Top-frame navigation resets per-document backend ref caches cleanly
  sb.debuggerEvent(TAB, "Page.frameNavigated", { frame: { id: "f-main", loaderId: "L2", url: "https://app.example.com/other" } });
  const r3 = (await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB })).response;
  assert.equal(r3.ok, true);
  assert.equal(sb.eval(`state.tabSessions.get(${TAB}).backendToRef.size`), 4);
});

// --- 3. Multi-Frame CDP AX: Same-Origin Iframe + Cross-Origin OOPIF in Parallel with Bounded Timeout ---

test("CDP AX observes same-origin iframes (from DOMSnapshot contentDocumentIndex) and OOPIFs in parallel with coordinate translation", async (t) => {
  const bMain = createDOMSnapshotBuilder();
  const mainDoc = bMain.addDocument({ url: "https://parent.example/", title: "Parent", frameId: "main-f" });
  const subDoc = bMain.addDocument({ url: "https://parent.example/embed", title: "Embed", frameId: "same-f" });

  const mHtml = mainDoc.addNode({ name: "HTML", backendId: 1, bounds: [0, 0, 1280, 800] });
  const mBody = mainDoc.addNode({ parent: mHtml, name: "BODY", backendId: 2, bounds: [0, 0, 1280, 800] });
  mainDoc.addNode({ parent: mBody, name: "BUTTON", backendId: 10, bounds: [10, 10, 100, 30] });
  // Same-origin iframe at (100, 200)
  mainDoc.addNode({ parent: mBody, name: "IFRAME", backendId: 11, attrs: { src: "https://parent.example/embed", title: "Same Frame" }, contentDocIdx: subDoc.docIdx, bounds: [100, 200, 400, 300] });
  // Cross-origin OOPIF iframe at (600, 150)
  mainDoc.addNode({ parent: mBody, name: "IFRAME", backendId: 12, attrs: { src: "https://payments.third.example/card", title: "Card Form" }, bounds: [600, 150, 400, 300] });

  const sHtml = subDoc.addNode({ name: "HTML", backendId: 201, bounds: [0, 0, 400, 300] });
  const sBody = subDoc.addNode({ parent: sHtml, name: "BODY", backendId: 202, bounds: [0, 0, 400, 300] });
  subDoc.addNode({ parent: sBody, name: "BUTTON", backendId: 210, bounds: [25, 40, 90, 30] });

  const bOopif = createDOMSnapshotBuilder();
  const oDoc = bOopif.addDocument({ url: "https://payments.third.example/card", title: "Card", frameId: "oopif-target-1" });
  const oHtml = oDoc.addNode({ name: "HTML", backendId: 301, bounds: [0, 0, 400, 300] });
  const oBody = oDoc.addNode({ parent: oHtml, name: "BODY", backendId: 302, bounds: [0, 0, 400, 300] });
  oDoc.addNode({ parent: oBody, name: "INPUT", backendId: 310, attrs: { type: "text", autocomplete: "cc-number", placeholder: "Card Number" }, inputVal: "4111111111111111", bounds: [15, 20, 200, 32] });

  const mainSnap = bMain.build();
  const oopifSnap = bOopif.build();

  let inFlightAx = 0;
  let maxInFlightAx = 0;
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://parent.example/", title: "Parent", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: async (tabId, method, params, sessionId) => {
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("window.innerWidth, height: window.innerHeight")) {
        return { result: { value: { width: 1280, height: 800, scale: 1 } } };
      }
      if (method === "Page.getFrameTree" && !sessionId) {
        return {
          frameTree: {
            frame: { id: "main-f", loaderId: "L1", url: "https://parent.example/" },
            childFrames: [{ frame: { id: "same-f", url: "https://parent.example/embed" } }]
          }
        };
      }
      if (method === "DOMSnapshot.captureSnapshot") {
        return sessionId === "oopif-sess-1" ? oopifSnap : mainSnap;
      }
      if (method === "Accessibility.getFullAXTree") {
        inFlightAx += 1;
        maxInFlightAx = Math.max(maxInFlightAx, inFlightAx);
        await new Promise((r) => setTimeout(r, 20));
        inFlightAx -= 1;
        if (sessionId === "oopif-sess-1") {
          return {
            nodes: [
              axNode("o1", "RootWebArea", { backendDOMNodeId: 301, childIds: ["o2"] }),
              axNode("o2", "textbox", { name: "Card Number", value: "4111111111111111", backendDOMNodeId: 310, parentId: "o1" })
            ]
          };
        }
        if (params?.frameId === "same-f") {
          return {
            nodes: [
              axNode("s1", "RootWebArea", { backendDOMNodeId: 201, childIds: ["s2"] }),
              axNode("s2", "button", { name: "Embed Button", backendDOMNodeId: 210, parentId: "s1" })
            ]
          };
        }
        return {
          nodes: [
            axNode("m1", "RootWebArea", { backendDOMNodeId: 1, childIds: ["m2"] }),
            axNode("m2", "button", { name: "Parent Button", backendDOMNodeId: 10, parentId: "m1" })
          ]
        };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  // Attach tab first then attach OOPIF child target.
  await sb.call("ensureAttached", TAB);
  sb.debuggerEvent(TAB, "Target.attachedToTarget", {
    sessionId: "oopif-sess-1",
    targetInfo: { targetId: "oopif-target-1", type: "iframe", url: "https://payments.third.example/card", title: "Card" }
  });
  await new Promise((r) => setTimeout(r, 15));

  const { response } = await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB });
  assert.equal(response.ok, true, JSON.stringify(response.error));

  const els = response.snapshot.elements;
  const parentBtn = els.find((e) => e.title === "Parent Button");
  const embedBtn = els.find((e) => e.title === "Embed Button");
  const cardInput = els.find((e) => e.title === "Card Number");

  assert.ok(parentBtn && embedBtn && cardInput, `expected elements from all 3 frames, got ${JSON.stringify(els.map((e) => e.title))}`);
  // Coordinate translation from iframe bounds!
  assert.deepEqual([embedBtn.frame.x, embedBtn.frame.y], [125, 240], "same-origin iframe offset (100,200) applied");
  assert.deepEqual([cardInput.frame.x, cardInput.frame.y], [615, 170], "OOPIF offset (600,150) applied");
  assert.equal(cardInput.value, "••••", "OOPIF cc-number PII redacted");
  assert.ok(maxInFlightAx >= 2, `expected parallel Wave 2 Accessibility.getFullAXTree across frames (maxInFlight=${maxInFlightAx})`);
});

// --- 4. Cached __usemacDomRuntimeV1 JS Fallback: Avoids 44 KB Re-Injection, Auto-Reinstalls, Zero data-usemac-id Writes, Bounded maxScan ---

function createMinimalJsDomHost({ elementCount = 2, hiddenBeforeVisible = 0, includeIframe = false, includeIndicator = false } = {}) {
  let setAttrCalls = [];
  let computedStyleCalls = 0;

  class El {
    constructor(tag, opts = {}) {
      this.tagName = tag.toUpperCase();
      this.nodeType = 1;
      this.attributes = new Map();
      this.children = [];
      this.parentElement = null;
      this.shadowRoot = null;
      this.style = {
        display: opts.display || "block",
        visibility: opts.visibility || "visible",
        opacity: opts.opacity ?? "1",
        position: "static",
        zIndex: "auto",
        overflowX: opts.overflowX || "visible",
        overflowY: opts.overflowY || "visible",
        cursor: "auto"
      };
      this._rect = opts.rect || { left: 20, top: 20, width: 100, height: 32 };
      this._text = opts.text || "";
      this.value = opts.value || "";
      this.type = opts.type || "";
      this.disabled = false;
      this.isContentEditable = false;
      this.scrollLeft = 0;
      this.scrollTop = 0;
      this.clientWidth = this._rect.width;
      this.clientHeight = this._rect.height;
      this.scrollWidth = opts.scrollWidth ?? this._rect.width;
      this.scrollHeight = opts.scrollHeight ?? this._rect.height;
      this._connected = true;
      if (opts.id) this.attributes.set("id", opts.id);
      if (opts.role) this.attributes.set("role", opts.role);
    }
    get isConnected() { return this._connected; }
    get id() { return this.attributes.get("id") || ""; }
    get className() { return this.attributes.get("class") || ""; }
    get innerText() { return this._text || this.children.map((c) => c.innerText).filter(Boolean).join("\n"); }
    get textContent() { return this.innerText; }
    getAttribute(name) { return this.attributes.has(name) ? this.attributes.get(name) : null; }
    setAttribute(name, val) {
      setAttrCalls.push({ tag: this.tagName, name, val });
      this.attributes.set(name, String(val));
    }
    appendChild(child) {
      child.parentElement = this;
      this.children.push(child);
      return child;
    }
    getBoundingClientRect() {
      const r = this._rect;
      return { left: r.left, top: r.top, width: r.width, height: r.height, right: r.left + r.width, bottom: r.top + r.height };
    }
    getClientRects() { return this._rect.width >= 2 && this._rect.height >= 2 ? [this.getBoundingClientRect()] : []; }
    matches(sel) {
      return sel.split(",").map((s) => s.trim()).some((part) => {
        if (part === "*") return true;
        if (part === "label[for]") return this.tagName === "LABEL" && this.attributes.has("for");
        if (part === 'input[type="file"]') return this.tagName === "INPUT" && this.type === "file";
        if (part.startsWith("[")) return false;
        return this.tagName.toLowerCase() === part.toLowerCase();
      });
    }
    querySelectorAll(sel) {
      const out = [];
      const walk = (n) => {
        for (const ch of n.children) {
          if (ch.matches(sel)) out.push(ch);
          walk(ch);
        }
      };
      walk(this);
      return out;
    }
    querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
  }

  const html = new El("html", { rect: { left: 0, top: 0, width: 1280, height: 1600 } });
  const body = new El("body", { rect: { left: 0, top: 0, width: 1280, height: 1600 } });
  html.appendChild(body);

  if (includeIndicator) {
    const ind = new El("usemac-tab-indicator", { rect: { left: 500, top: 10, width: 280, height: 30 } });
    ind.appendChild(new El("button", { text: "Stop", rect: { left: 700, top: 12, width: 50, height: 24 } }));
    html.appendChild(ind);
  }
  if (includeIframe) {
    body.appendChild(new El("iframe", { rect: { left: 0, top: 0, width: 400, height: 300 } }));
  }
  for (let i = 0; i < hiddenBeforeVisible; i++) {
    body.appendChild(new El("button", { text: `Hidden ${i}`, display: "none", rect: { left: 0, top: 0, width: 0, height: 0 } }));
  }
  for (let i = 0; i < elementCount; i++) {
    body.appendChild(new El("button", { id: `btn-${i}`, text: `Action ${i}`, rect: { left: 20, top: 40 + i * 40, width: 120, height: 32 } }));
  }
  body.appendChild(new El("div", {
    overflowY: "auto",
    scrollHeight: 1200,
    rect: { left: 10, top: 200, width: 400, height: 200 }
  }));

  const doc = {
    title: "JS Fallback Page",
    documentElement: html,
    body,
    activeElement: body,
    hasFocus: () => true,
    getElementById: (id) => html.querySelectorAll("*").find((e) => e.id === id) || null,
    getElementsByTagName: (tag) => html.querySelectorAll(tag),
    querySelector: (s) => html.querySelector(s),
    querySelectorAll: (s) => html.querySelectorAll(s),
    elementFromPoint: () => body
  };

  const win = {
    document: doc,
    location: { href: "https://fallback.example/page" },
    navigator: {},
    innerWidth: 1280,
    innerHeight: 800,
    devicePixelRatio: 2,
    scrollX: 0,
    scrollY: 0,
    WeakMap, WeakRef, Map, Set, Promise, performance, console,
    getComputedStyle: (el) => {
      computedStyleCalls += 1;
      return el?.style || { display: "block", visibility: "visible", opacity: "1", overflowY: "visible", overflowX: "visible" };
    }
  };
  win.window = win;
  win.globalThis = win;
  vm.createContext(win);

  const evalLengths = [];
  const cdp = (tabId, method, params) => {
    if (method === "Runtime.evaluate") {
      const expr = String(params?.expression || "");
      evalLengths.push({ len: expr.length, expr });
      const val = vm.runInContext(expr, win);
      return { result: { value: val === undefined ? undefined : JSON.parse(JSON.stringify(val)) } };
    }
    return undefined;
  };

  return {
    win,
    body,
    cdp,
    evalLengths,
    getSetAttrCalls: () => setAttrCalls,
    getComputedStyleCalls: () => computedStyleCalls,
    resetCounters: () => { setAttrCalls = []; computedStyleCalls = 0; }
  };
}

test("cached __usemacDomRuntimeV1 skips 44 KB re-injection on 2nd observe, auto-reinstalls on reset, avoids data-usemac-id writes, and skips Page.getFrameTree on 0-iframe pages", async (t) => {
  const host = createMinimalJsDomHost({ elementCount: 3, includeIndicator: true });
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://fallback.example/page", title: "JS Fallback Page", active: false }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => host.cdp(tabId, method, params)
  });
  t.after(() => sb.dispose());

  // 1st observe: installs __usemacDomRuntimeV1 + observes in 1 call (CDP AX falls back cleanly because mock has no DOMSnapshot).
  const first = (await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB })).response;
  assert.equal(first.ok, true, JSON.stringify(first.error));
  assert.equal(first.snapshot.elements.length, 3);
  assert.ok(!first.snapshot.elements.some((e) => e.title === "Stop"), "<usemac-tab-indicator> skipped on JS path too");
  assert.equal(host.getSetAttrCalls().length, 0, "ZERO data-usemac-id setAttribute DOM mutations in Pass 2");
  // Verify findByUsemacId still resolves @b1 purely from __usemacRefRegistry!
  const foundId = vm.runInContext('globalThis.__usemacRefRegistry.idToNode.get("@b1")?.deref()?.id', host.win);
  assert.equal(foundId, "btn-0");

  const observeEvalsAfter1 = host.evalLengths.filter((e) => e.expr.includes("__usemacDomRuntimeV1"));
  assert.equal(observeEvalsAfter1.length, 1);
  assert.ok(observeEvalsAfter1[0].len > 10000, `1st observe installs full runtime (${observeEvalsAfter1[0].len} B)`);

  // Clear recorded calls before 2nd observe so we can assert ZERO Page.getFrameTree and tiny cached call!
  const callsBefore2 = sb.calls.length;
  host.evalLengths.length = 0;

  const second = (await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB })).response;
  assert.equal(second.ok, true);
  assert.equal(second.snapshot.elements.length, 3);
  assert.equal(second.snapshot.diff, null, "full mode does not duplicate elements inside snapshot.diff");

  const observeEvals2 = host.evalLengths.filter((e) => e.expr.includes("__usemacDomRuntimeV1"));
  assert.equal(observeEvals2.length, 1, "2nd observe takes exactly 1 tiny cached Runtime.evaluate");
  assert.ok(observeEvals2[0].len < 450, `2nd observe sends tiny cached invocation (${observeEvals2[0].len} B instead of 44 KB)`);

  const newCalls = sb.calls.slice(callsBefore2);
  const frameTreeCalls2 = newCalls.filter((c) => c.api === "debugger.sendCommand" && c.args[1] === "Page.getFrameTree");
  assert.equal(frameTreeCalls2.length, 0, "0-iframe page skips Page.getFrameTree completely on warm observe");

  // Simulate context reload wiping globalThis.__usemacDomRuntimeV1 -> auto-reinstalls transparently!
  vm.runInContext("delete globalThis.__usemacDomRuntimeV1;", host.win);
  host.evalLengths.length = 0;
  const third = (await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB })).response;
  assert.equal(third.ok, true);
  assert.equal(third.snapshot.elements.length, 3);
  const observeEvals3 = host.evalLengths.filter((e) => e.expr.includes("__usemacDomRuntimeV1"));
  assert.equal(observeEvals3.length, 2, "tiny miss probe followed by 1 auto-reinstall call");
  assert.ok(observeEvals3[0].len < 450);
  assert.ok(observeEvals3[1].len > 10000);

  // Interactive mode skips readableText, tablesMarkdown, and scrollableContainers!
  host.resetCounters();
  const interactive = (await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB, observationMode: "interactive" })).response;
  assert.equal(interactive.ok, true);
  assert.equal(interactive.snapshot.pageState.readableText, null, "interactive mode skips readableText");
  assert.equal(interactive.snapshot.pageState.tablesMarkdown, null, "interactive mode skips tablesMarkdown");
  assert.deepEqual(interactive.snapshot.pageState.scrollableContainers, [], "interactive mode skips 600x getComputedStyle scrollable scan");
});

test("bounded maxVisits loop stops early on thousands of hidden nodes without scanning entire DOM", async (t) => {
  const host = createMinimalJsDomHost({ elementCount: 2, hiddenBeforeVisible: 4000 });
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://fallback.example/huge", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => host.cdp(tabId, method, params)
  });
  t.after(() => sb.dispose());

  host.resetCounters();
  const res = (await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB, maxElements: 50, observationMode: "interactive" })).response;
  assert.equal(res.ok, true);
  // Display:none elements bail before getComputedStyle + maxVisits caps scan -> nearly zero getComputedStyle calls!
  assert.ok(
    host.getComputedStyleCalls() < 50,
    `expected <50 getComputedStyle calls across 4000 hidden nodes, got ${host.getComputedStyleCalls()}`
  );
});

// --- 5. Parallel Iframe Discovery & Same-Loader Caching (dom-frames.js) ---

test("discoverChildFrames skips Page.getFrameTree when topHasIframes=false, discovers multiple iframes in parallel, and caches geometry + isolated worlds within same loader", async (t) => {
  let inFlightOwner = 0;
  let maxInFlightOwner = 0;
  let ownerCalls = 0;
  let resolveCalls = 0;
  let callFnCalls = 0;
  let worldCalls = 0;
  let frameTreeCalls = 0;

  const childFrameDefs = [
    { id: "cf-1", url: "https://app.example.com/f1", loaderId: "L-1", rect: { visible: true, x: 10, y: 10, width: 300, height: 200, title: "F1" } },
    { id: "cf-2", url: "https://app.example.com/f2", loaderId: "L-1", rect: { visible: true, x: 320, y: 10, width: 300, height: 200, title: "F2" } },
    { id: "cf-3", url: "https://app.example.com/f3", loaderId: "L-1", rect: { visible: true, x: 10, y: 220, width: 300, height: 200, title: "F3" } },
    { id: "cf-4", url: "https://app.example.com/f4", loaderId: "L-1", rect: { visible: true, x: 320, y: 220, width: 300, height: 200, title: "F4" } }
  ];
  const byId = new Map(childFrameDefs.map((f, i) => [f.id, { ...f, backendNodeId: 500 + i, objectId: `obj-${i}`, worldId: 900 + i }]));

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example.com/", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: async (tabId, method, params) => {
      if (method === "Page.getFrameTree") {
        frameTreeCalls += 1;
        return {
          frameTree: {
            frame: { id: "top-f", loaderId: "L-1", url: "https://app.example.com/" },
            childFrames: childFrameDefs.map((f) => ({ frame: { id: f.id, url: f.url, loaderId: f.loaderId } }))
          }
        };
      }
      if (method === "DOM.getFrameOwner") {
        ownerCalls += 1;
        inFlightOwner += 1;
        maxInFlightOwner = Math.max(maxInFlightOwner, inFlightOwner);
        await new Promise((r) => setTimeout(r, 25));
        inFlightOwner -= 1;
        const info = byId.get(params.frameId);
        return { backendNodeId: info.backendNodeId };
      }
      if (method === "DOM.resolveNode") {
        resolveCalls += 1;
        await new Promise((r) => setTimeout(r, 15));
        const info = Array.from(byId.values()).find((x) => x.backendNodeId === params.backendNodeId);
        return { object: { objectId: info.objectId } };
      }
      if (method === "Runtime.callFunctionOn") {
        callFnCalls += 1;
        await new Promise((r) => setTimeout(r, 15));
        const info = Array.from(byId.values()).find((x) => x.objectId === params.objectId);
        return { result: { value: info.rect } };
      }
      if (method === "Page.createIsolatedWorld") {
        worldCalls += 1;
        await new Promise((r) => setTimeout(r, 15));
        const info = byId.get(params.frameId);
        return { executionContextId: info.worldId };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  await sb.call("ensureAttached", TAB);
  frameTreeCalls = 0;

  // 1) Fast-path skip when topHasIframes === false and no OOPIFs
  const skipped = await sb.call("discoverChildFrames", TAB, { topHasIframes: false });
  assert.deepEqual(Array.from(skipped), []);
  assert.equal(frameTreeCalls, 0, "Page.getFrameTree skipped when topHasIframes=false and childTargets.size=0");

  // 2) Parallel discovery across 4 same-origin iframes (serial would take 4 * 70ms = 280ms+)
  const t0 = performance.now();
  const frames1 = await sb.call("discoverChildFrames", TAB);
  const elapsedParallel = performance.now() - t0;
  assert.equal(frames1.length, 4);
  assert.equal(maxInFlightOwner, 4, `expected all 4 DOM.getFrameOwner calls in flight concurrently, got ${maxInFlightOwner}`);
  assert.ok(elapsedParallel < 220, `parallel discovery of 4 frames took ${elapsedParallel.toFixed(1)}ms (serial would be >=280ms)`);
  assert.equal(ownerCalls, 4);
  assert.equal(resolveCalls, 4);
  assert.equal(callFnCalls, 4);
  assert.equal(worldCalls, 4);

  // 3) Second discovery within the same document loader hits frame geometry + isolated world caches (0 extra owner/world calls)!
  ownerCalls = 0;
  resolveCalls = 0;
  callFnCalls = 0;
  worldCalls = 0;
  const frames2 = await sb.call("discoverChildFrames", TAB);
  assert.equal(frames2.length, 4);
  assert.equal(ownerCalls, 0, "frame owner backendNodeId cached");
  assert.equal(resolveCalls, 0, "frame geometry cached within same loader");
  assert.equal(callFnCalls, 0, "frame rect callFunctionOn skipped via cache");
  assert.equal(worldCalls, 0, "isolatedWorld contextId cached within same loader");
});

// --- 6. Pure DOMSnapshot HTML Table Extraction + Optional Peer Hooks (ensureDomainEnabled, waitForAXQuiet) ---

test("observeTabViaCDPAX extracts HTML tables purely from DOMSnapshot and integrates with optional ensureDomainEnabled / waitForAXQuiet hooks", async (t) => {
  const b = createDOMSnapshotBuilder();
  const doc = b.addDocument({ url: "https://data.example/report", title: "Report", frameId: "rep-f1" });
  const html = doc.addNode({ name: "HTML", backendId: 1, bounds: [0, 0, 1280, 800] });
  const body = doc.addNode({ parent: html, name: "BODY", backendId: 2, bounds: [0, 0, 1280, 800] });
  const tbl = doc.addNode({ parent: body, name: "TABLE", backendId: 10, bounds: [20, 40, 500, 120] });
  const tr1 = doc.addNode({ parent: tbl, name: "TR", backendId: 11, bounds: [20, 40, 500, 40] });
  const th1 = doc.addNode({ parent: tr1, name: "TH", backendId: 12, bounds: [20, 40, 250, 40] });
  doc.addNode({ parent: th1, type: 3, name: "#text", value: "Metric" });
  const th2 = doc.addNode({ parent: tr1, name: "TH", backendId: 13, bounds: [270, 40, 250, 40] });
  doc.addNode({ parent: th2, type: 3, name: "#text", value: "Value" });
  const tr2 = doc.addNode({ parent: tbl, name: "TR", backendId: 14, bounds: [20, 80, 500, 40] });
  const td1 = doc.addNode({ parent: tr2, name: "TD", backendId: 15, bounds: [20, 80, 250, 40] });
  doc.addNode({ parent: td1, type: 3, name: "#text", value: "Latency" });
  const td2 = doc.addNode({ parent: tr2, name: "TD", backendId: 16, bounds: [270, 80, 250, 40] });
  doc.addNode({ parent: td2, type: 3, name: "#text", value: "12ms" });

  const snapPayload = b.build();
  const axPayload = {
    nodes: [
      axNode("1", "RootWebArea", { name: "Report", backendDOMNodeId: 1, childIds: ["2"] }),
      axNode("2", "table", { backendDOMNodeId: 10, parentId: "1" })
    ]
  };

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://data.example/report", active: false }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method) => {
      if (method === "Page.getFrameTree") return { frameTree: { frame: { id: "rep-f1", loaderId: "L1" } } };
      if (method === "DOMSnapshot.captureSnapshot") return snapPayload;
      if (method === "Accessibility.getFullAXTree") return axPayload;
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  // Inject optional peer helpers (simulating merged @ext-load-and-preview branch).
  sb.eval(`
    globalThis.__peerHooksCalled = [];
    globalThis.ensureDomainEnabled = async (tabId, domain, sessionId) => {
      globalThis.__peerHooksCalled.push("ensureDomainEnabled:" + domain + ":" + (sessionId || "top"));
    };
    globalThis.waitForAXQuiet = async (tabId, opts) => {
      globalThis.__peerHooksCalled.push("waitForAXQuiet:" + Boolean(opts?.postNav));
    };
  `);

  await sb.call("ensureAttached", TAB);
  const directRes = await sb.call("observeTabViaCDPAX", TAB, { includeTables: true, includeText: false, waitForAXQuiet: true });
  assert.ok(directRes, "observeTabViaCDPAX succeeded");
  assert.match(directRes.pageState.tablesMarkdown, /\| Metric \| Value \|/);
  assert.match(directRes.pageState.tablesMarkdown, /\| Latency \| 12ms \|/);

  const hooks = JSON.parse(sb.eval("JSON.stringify(globalThis.__peerHooksCalled)"));
  assert.ok(hooks.includes("ensureDomainEnabled:Accessibility:top"), "uses ensureDomainEnabled when available");
  assert.ok(hooks.includes("waitForAXQuiet:false"), "calls waitForAXQuiet when available & requested");
});

// --- 7. Bounded OOPIF Timeout in CDP AX ---

test("observeTabViaCDPAX enforces bounded deadline on a hung OOPIF and still returns main-frame snapshot", async (t) => {
  const b = createDOMSnapshotBuilder();
  const doc = b.addDocument({ url: "https://main.example/", title: "Main", frameId: "main-only" });
  const html = doc.addNode({ name: "HTML", backendId: 1, bounds: [0, 0, 1280, 800] });
  const body = doc.addNode({ parent: html, name: "BODY", backendId: 2, bounds: [0, 0, 1280, 800] });
  doc.addNode({ parent: body, name: "BUTTON", backendId: 10, bounds: [20, 20, 100, 30] });
  doc.addNode({ parent: body, name: "IFRAME", backendId: 11, attrs: { src: "https://slow-oopif.example/hang" }, bounds: [400, 50, 300, 200] });

  const mainSnap = b.build();
  const mainAx = {
    nodes: [
      axNode("1", "RootWebArea", { name: "Main", backendDOMNodeId: 1, childIds: ["2"] }),
      axNode("2", "button", { name: "Still Responsive", backendDOMNodeId: 10, parentId: "1" })
    ]
  };

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://main.example/", active: false }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params, sessionId) => {
      if (sessionId === "hung-oopif" && (method === "DOMSnapshot.captureSnapshot" || method === "Accessibility.getFullAXTree")) {
        return new Promise(() => {}); // intentionally hangs forever
      }
      if (method === "Page.getFrameTree") return { frameTree: { frame: { id: "main-only", loaderId: "L1" } } };
      if (method === "DOMSnapshot.captureSnapshot") return mainSnap;
      if (method === "Accessibility.getFullAXTree") return mainAx;
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  await sb.call("ensureAttached", TAB);
  sb.debuggerEvent(TAB, "Target.attachedToTarget", {
    sessionId: "hung-oopif",
    targetInfo: { targetId: "hung-target", type: "iframe", url: "https://slow-oopif.example/hang", title: "Slow" }
  });
  await new Promise((r) => setTimeout(r, 15));

  const t0 = performance.now();
  const { response } = await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB });
  const elapsed = performance.now() - t0;
  assert.equal(response.ok, true, JSON.stringify(response.error));
  assert.equal(response.snapshot.elements.length, 1);
  assert.equal(response.snapshot.elements[0].title, "Still Responsive");
  assert.ok(elapsed < 1200, `hung OOPIF bounded cleanly in ${elapsed.toFixed(0)}ms`);
});

// --- 8. Regression: Per-Frame Namespaced Synthetic AX IDs, Filter Suppression of axNodes, preferCdpAx & includeOffscreen Wire Forwarding ---

test("CDP AX namespaces synthetic nodeIds per frame across main frame, same-origin iframe, and OOPIF without collisions", async (t) => {
  const bMain = createDOMSnapshotBuilder();
  const mainDoc = bMain.addDocument({ url: "https://parent.example/", title: "Parent", frameId: "main-f" });
  const subDoc = bMain.addDocument({ url: "https://parent.example/embed", title: "Embed", frameId: "same-f" });

  const mHtml = mainDoc.addNode({ name: "HTML", backendId: 1, bounds: [0, 0, 1280, 800] });
  const mBody = mainDoc.addNode({ parent: mHtml, name: "BODY", backendId: 2, bounds: [0, 0, 1280, 800] });
  mainDoc.addNode({ parent: mBody, name: "BUTTON", backendId: 10, bounds: [10, 10, 100, 30] });
  mainDoc.addNode({ parent: mBody, name: "IFRAME", backendId: 11, attrs: { src: "https://parent.example/embed", title: "Same Frame" }, contentDocIdx: subDoc.docIdx, bounds: [100, 200, 400, 300] });
  mainDoc.addNode({ parent: mBody, name: "IFRAME", backendId: 12, attrs: { src: "https://widget.third.example/panel", title: "Widget" }, bounds: [600, 150, 400, 300] });

  const sHtml = subDoc.addNode({ name: "HTML", backendId: 201, bounds: [0, 0, 400, 300] });
  const sBody = subDoc.addNode({ parent: sHtml, name: "BODY", backendId: 202, bounds: [0, 0, 400, 300] });
  subDoc.addNode({ parent: sBody, name: "BUTTON", backendId: 210, bounds: [25, 40, 90, 30] });

  const bOopif = createDOMSnapshotBuilder();
  const oDoc = bOopif.addDocument({ url: "https://widget.third.example/panel", title: "Widget", frameId: "oopif-t1" });
  const oHtml = oDoc.addNode({ name: "HTML", backendId: 301, bounds: [0, 0, 400, 300] });
  const oBody = oDoc.addNode({ parent: oHtml, name: "BODY", backendId: 302, bounds: [0, 0, 400, 300] });
  oDoc.addNode({ parent: oBody, name: "BUTTON", backendId: 310, bounds: [15, 20, 120, 32] });

  const mainSnap = bMain.build();
  const oopifSnap = bOopif.build();

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://parent.example/", title: "Parent", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params, sessionId) => {
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("window.innerWidth, height: window.innerHeight")) {
        return { result: { value: { width: 1280, height: 800, scale: 1 } } };
      }
      if (method === "Page.getFrameTree" && !sessionId) {
        return {
          frameTree: {
            frame: { id: "main-f", loaderId: "L1", url: "https://parent.example/" },
            childFrames: [{ frame: { id: "same-f", url: "https://parent.example/embed" } }]
          }
        };
      }
      if (method === "DOMSnapshot.captureSnapshot") return sessionId === "oopif-s1" ? oopifSnap : mainSnap;
      if (method === "Accessibility.getFullAXTree") {
        if (sessionId === "oopif-s1") {
          return {
            nodes: [
              axNode("o1", "RootWebArea", { name: "Widget", backendDOMNodeId: 301, childIds: ["o2"] }),
              axNode("o2", "button", { name: "Widget Go", backendDOMNodeId: 310, parentId: "o1" })
            ]
          };
        }
        if (params?.frameId === "same-f") {
          return {
            nodes: [
              axNode("s1", "RootWebArea", { name: "Embed", backendDOMNodeId: 201, childIds: ["s2"] }),
              axNode("s2", "button", { name: "Embed Go", backendDOMNodeId: 210, parentId: "s1" })
            ]
          };
        }
        return {
          nodes: [
            axNode("m1", "RootWebArea", { name: "Parent", backendDOMNodeId: 1, childIds: ["m2"] }),
            axNode("m2", "button", { name: "Parent Go", backendDOMNodeId: 10, parentId: "m1" })
          ]
        };
      }
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  await sb.call("ensureAttached", TAB);
  sb.debuggerEvent(TAB, "Target.attachedToTarget", {
    sessionId: "oopif-s1",
    targetInfo: { targetId: "oopif-t1", type: "iframe", url: "https://widget.third.example/panel", title: "Widget" }
  });
  await new Promise((r) => setTimeout(r, 15));

  const { response } = await sb.request({ type: "request", id: nextId(), command: "observe", tabId: TAB });
  assert.equal(response.ok, true, JSON.stringify(response.error));

  const axNodes = response.snapshot.axNodes;
  assert.ok(Array.isArray(axNodes) && axNodes.length >= 6);
  const allNodeIds = axNodes.map((n) => n.nodeId);
  assert.equal(new Set(allNodeIds).size, allNodeIds.length, `expected globally unique axNodes nodeIds, got ${JSON.stringify(allNodeIds)}`);

  const mainRoot = axNodes.find((n) => n.role === "RootWebArea" && n.name === "Parent");
  const sameRoot = axNodes.find((n) => n.role === "RootWebArea" && n.name === "Embed");
  const oopifRoot = axNodes.find((n) => n.role === "RootWebArea" && n.name === "Widget");
  assert.equal(mainRoot.nodeId, "top:ax:1");
  assert.equal(sameRoot.nodeId, "frame:same-f:ax:1");
  assert.equal(oopifRoot.nodeId, "oopif:oopif-s1:ax:1");
  assert.equal(mainRoot.refId, undefined);
  assert.equal(mainRoot.id, undefined, "structural synthetic AX nodes omit id so older decoders never promote them to refId");

  const mainBtn = axNodes.find((n) => n.name === "Parent Go");
  const sameBtn = axNodes.find((n) => n.name === "Embed Go");
  const oopifBtn = axNodes.find((n) => n.name === "Widget Go");
  assert.equal(mainBtn.parentId, "top:ax:1");
  assert.equal(sameBtn.parentId, "frame:same-f:ax:1");
  assert.equal(oopifBtn.parentId, "oopif:oopif-s1:ax:1");
  assert.ok(mainBtn.refId?.startsWith("@b") && mainBtn.nodeId === mainBtn.refId);
  assert.ok(sameBtn.refId?.startsWith("@b") && sameBtn.nodeId === sameBtn.refId);
  assert.ok(oopifBtn.refId?.startsWith("@b") && oopifBtn.nodeId === oopifBtn.refId);
});

test("CDP AX suppresses snapshot.axNodes when filter.role or filter.text is active, while keeping axNodes for viewportOnly", async (t) => {
  const b = createDOMSnapshotBuilder();
  const doc = b.addDocument({ url: "https://app.example/filter", title: "Filter", frameId: "f-flt", contentHeight: 2400 });
  const html = doc.addNode({ name: "HTML", backendId: 1, bounds: [0, 0, 1280, 2400] });
  const body = doc.addNode({ parent: html, name: "BODY", backendId: 2, bounds: [0, 0, 1280, 2400] });
  doc.addNode({ parent: body, name: "BUTTON", backendId: 10, bounds: [20, 20, 100, 32] });
  doc.addNode({ parent: body, name: "A", backendId: 11, attrs: { href: "https://app.example/docs" }, bounds: [20, 70, 120, 24] });
  doc.addNode({ parent: body, name: "BUTTON", backendId: 12, bounds: [20, 1800, 120, 32] });

  const snapPayload = b.build();
  const axPayload = {
    nodes: [
      axNode("1", "RootWebArea", { name: "Filter", backendDOMNodeId: 1, childIds: ["10", "11", "12"] }),
      axNode("10", "button", { name: "Save Draft", backendDOMNodeId: 10, parentId: "1" }),
      axNode("11", "link", { name: "Read Docs", url: "https://app.example/docs", backendDOMNodeId: 11, parentId: "1" }),
      axNode("12", "button", { name: "Offscreen Action", backendDOMNodeId: 12, parentId: "1" })
    ]
  };

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://app.example/filter", title: "Filter", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("window.innerWidth, height: window.innerHeight")) {
        return { result: { value: { width: 1280, height: 800, scale: 1 } } };
      }
      if (method === "Page.getFrameTree") return { frameTree: { frame: { id: "f-flt", loaderId: "L1" } } };
      if (method === "DOMSnapshot.captureSnapshot") return snapPayload;
      if (method === "Accessibility.getFullAXTree") return axPayload;
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  // 1) filter.role suppresses unfiltered snapshot.axNodes while returning filtered elements
  const byRole = (await sb.request({
    type: "request",
    id: nextId(),
    command: "observe",
    tabId: TAB,
    filter: { role: "link" }
  })).response;
  assert.equal(byRole.ok, true);
  assert.deepEqual(byRole.snapshot.elements.map((e) => e.title), ["Read Docs"]);
  assert.equal(byRole.snapshot.axNodes, undefined, "filter.role suppresses unfiltered snapshot.axNodes");

  // 2) filter.text suppresses unfiltered snapshot.axNodes while returning matching elements
  const byText = (await sb.request({
    type: "request",
    id: nextId(),
    command: "observe",
    tabId: TAB,
    filter: { text: "Save" }
  })).response;
  assert.equal(byText.ok, true);
  assert.deepEqual(byText.snapshot.elements.map((e) => e.title), ["Save Draft"]);
  assert.equal(byText.snapshot.axNodes, undefined, "filter.text suppresses unfiltered snapshot.axNodes");

  // 3) viewportOnly without role/text still emits axNodes (with offscreen culled)
  const byViewport = (await sb.request({
    type: "request",
    id: nextId(),
    command: "observe",
    tabId: TAB,
    includeOffscreen: true,
    filter: { viewportOnly: true }
  })).response;
  assert.equal(byViewport.ok, true);
  assert.ok(Array.isArray(byViewport.snapshot.axNodes) && byViewport.snapshot.axNodes.length > 0);
  assert.ok(!byViewport.snapshot.axNodes.some((n) => n.name === "Offscreen Action"), "viewportOnly culls offscreen axNodes");
});

test("open, observe, and act forward preferCdpAx and includeOffscreen cleanly into observeTab", async (t) => {
  const host = createMinimalJsDomHost({ elementCount: 2 });
  const b = createDOMSnapshotBuilder();
  const doc = b.addDocument({ url: "https://fallback.example/page", title: "Wire Page", frameId: "f-wire", contentHeight: 2400 });
  const html = doc.addNode({ name: "HTML", backendId: 1, bounds: [0, 0, 1280, 2400] });
  const body = doc.addNode({ parent: html, name: "BODY", backendId: 2, bounds: [0, 0, 1280, 2400] });
  doc.addNode({ parent: body, name: "BUTTON", backendId: 10, bounds: [20, 40, 120, 32] });
  doc.addNode({ parent: body, name: "BUTTON", backendId: 11, bounds: [20, 1900, 120, 32] });
  const cdpSnap = b.build();
  const cdpAx = {
    nodes: [
      axNode("1", "RootWebArea", { name: "Wire Page", backendDOMNodeId: 1, childIds: ["10", "11"] }),
      axNode("10", "button", { name: "CDP Visible", backendDOMNodeId: 10, parentId: "1" }),
      axNode("11", "button", { name: "CDP Offscreen", backendDOMNodeId: 11, parentId: "1" })
    ]
  };

  let domSnapshotCalls = 0;
  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://fallback.example/page", title: "Wire Page", active: false }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => {
      if (method === "Page.getFrameTree") return { frameTree: { frame: { id: "f-wire", loaderId: "L1" } } };
      if (method === "DOMSnapshot.captureSnapshot") {
        domSnapshotCalls += 1;
        return cdpSnap;
      }
      if (method === "Accessibility.getFullAXTree") return cdpAx;
      return host.cdp(tabId, method, params);
    }
  });
  t.after(() => sb.dispose());

  // 1) observe with preferCdpAx: false skips CDP AX and falls back to cached JS observer
  domSnapshotCalls = 0;
  const obsJs = (await sb.request({
    type: "request",
    id: nextId(),
    command: "observe",
    tabId: TAB,
    preferCdpAx: false
  })).response;
  assert.equal(obsJs.ok, true);
  assert.equal(domSnapshotCalls, 0, "observe preferCdpAx: false skips DOMSnapshot.captureSnapshot");
  assert.deepEqual(obsJs.snapshot.elements.map((e) => e.title), ["Action 0", "Action 1"]);

  // 2) observe with preferCdpAx: true + includeOffscreen: true overrides _cdpAxUnavailable and returns offscreen CDP elements
  sb.eval(`getOrCreateTabSession(${TAB})._cdpAxUnavailable = true;`);
  domSnapshotCalls = 0;
  const obsCdp = (await sb.request({
    type: "request",
    id: nextId(),
    command: "observe",
    tabId: TAB,
    preferCdpAx: true,
    includeOffscreen: true
  })).response;
  assert.equal(obsCdp.ok, true);
  assert.equal(domSnapshotCalls, 1, "observe preferCdpAx: true forces CDP AX path");
  assert.deepEqual(obsCdp.snapshot.elements.map((e) => e.title), ["CDP Visible", "CDP Offscreen"]);

  // 3) act forwards preferCdpAx: false and includeOffscreen: true into post-act observeTab
  domSnapshotCalls = 0;
  const actJs = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    observationMode: "full",
    preferCdpAx: false,
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(actJs.ok, true);
  assert.equal(domSnapshotCalls, 0, "act preferCdpAx: false skips CDP AX");
  assert.deepEqual(actJs.actionResult.observation.elements.map((e) => e.title), ["Action 0", "Action 1"]);

  const actCdpOffscreen = (await sb.request({
    type: "request",
    id: nextId(),
    command: "act",
    tabId: TAB,
    observationMode: "full",
    preferCdpAx: true,
    includeOffscreen: true,
    steps: [{ action: "wait", durationMs: 1 }]
  })).response;
  assert.equal(actCdpOffscreen.ok, true);
  assert.deepEqual(actCdpOffscreen.actionResult.observation.elements.map((e) => e.title), ["CDP Visible", "CDP Offscreen"]);

  // 4) open forwards preferCdpAx and includeOffscreen cleanly
  domSnapshotCalls = 0;
  const openJs = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    tabId: TAB,
    url: "https://fallback.example/page",
    stream: false,
    preferCdpAx: false
  })).response;
  assert.equal(openJs.ok, true);
  assert.equal(domSnapshotCalls, 0, "open preferCdpAx: false skips CDP AX");
  assert.deepEqual(openJs.snapshot.elements.map((e) => e.title), ["Action 0", "Action 1"]);

  const openCdpOffscreen = (await sb.request({
    type: "request",
    id: nextId(),
    command: "open",
    tabId: TAB,
    url: "https://fallback.example/page",
    stream: false,
    preferCdpAx: true,
    includeOffscreen: true
  })).response;
  assert.equal(openCdpOffscreen.ok, true);
  assert.deepEqual(openCdpOffscreen.snapshot.elements.map((e) => e.title), ["CDP Visible", "CDP Offscreen"]);
});

test("CDP AX divides DOMSnapshot physical bounds and scroll metrics by Retina devicePixelRatio", async (t) => {
  const b = createDOMSnapshotBuilder();
  // Simulate Chromium on macOS Retina (devicePixelRatio = 2): physical layout coordinates are 2x CSS px.
  const doc = b.addDocument({
    frameId: "retina-main",
    url: "https://retina.example/",
    title: "Retina",
    scrollOffsetX: 0,
    scrollOffsetY: 200, // 100 CSS px
    contentWidth: 2560, // 1280 CSS px
    contentHeight: 3200 // 1600 CSS px
  });
  const html = doc.addNode({ name: "HTML", backendId: 1, bounds: [0, 0, 2560, 3200] });
  const body = doc.addNode({ parent: html, name: "BODY", backendId: 2, bounds: [0, 0, 2560, 3200] });
  // Physical (1200, 1400) -> CSS (600, 700) - scrollY(100) = (600, 600), INSIDE 1280x800 viewport!
  doc.addNode({ parent: body, name: "A", backendId: 33, attrs: { href: "https://iana.org" }, bounds: [1200, 1400, 164, 38] });

  const domSnap = b.build();
  const axTree = {
    nodes: [
      axNode("1", "RootWebArea", { name: "Retina", backendDOMNodeId: 1, childIds: ["2"] }),
      axNode("2", "link", { name: "Learn more", backendDOMNodeId: 33, parentId: "1" })
    ]
  };

  const sb = createBackgroundSandbox({
    tabs: [{ id: TAB, windowId: 1, url: "https://retina.example/", title: "Retina", active: true }],
    windows: [{ id: 1, focused: true }],
    cdp: (tabId, method, params) => {
      if (method === "Runtime.evaluate" && String(params?.expression || "").includes("window.innerWidth, height: window.innerHeight")) {
        return { result: { value: { width: 1280, height: 800, scale: 2 } } };
      }
      if (method === "Page.getFrameTree") return { frameTree: { frame: { id: "retina-main", loaderId: "L1", url: "https://retina.example/" } } };
      if (method === "DOMSnapshot.captureSnapshot") return domSnap;
      if (method === "Accessibility.getFullAXTree") return axTree;
      return undefined;
    }
  });
  t.after(() => sb.dispose());

  const res = (await sb.request({
    type: "request",
    id: nextId(),
    command: "observe",
    tabId: TAB,
    observationMode: "full",
    includeOffscreen: false
  })).response;
  assert.equal(res.ok, true, JSON.stringify(res.error));
  assert.equal(res.snapshot.elements.length, 1, "Retina link inside CSS viewport must not be culled as offscreen");
  const link = res.snapshot.elements[0];
  assert.equal(link.title, "Learn more");
  assert.equal(link.offscreen, undefined);
  assert.deepEqual(link.frame, { x: 600, y: 600, width: 82, height: 19 });
  assert.equal(res.snapshot.pageState.scrollY, 100);
  assert.equal(res.snapshot.pageState.scrollWidth, 1280);
  assert.equal(res.snapshot.pageState.scrollHeight, 1600);
  assert.equal(res.snapshot.pageState.canScrollRight, false);
});
