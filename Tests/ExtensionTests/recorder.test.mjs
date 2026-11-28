import assert from "node:assert/strict";
import test from "node:test";
import vm from "node:vm";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox } = require("./support/background-sandbox.cjs");
const { createFakePages } = require("./support/fake-page.cjs");
const TAB = 61;
const recorderId = "skill-draft-test";
const generation = 7;
const BINDING = "__usemacRecorderEvent";
let nextId = 0;

async function waitFor(predicate, label) {
  const end = Date.now() + 2500;
  while (!predicate()) {
    if (Date.now() >= end) throw new Error(`Timed out waiting for ${label}`);
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
}

function make(t, fallback = () => undefined) {
  const pages = createFakePages((tabId, method, params) => fallback(tabId, method, params, pages));
  const sb = createBackgroundSandbox({
    tabs: [
      { id: TAB, url: "https://example.com/safe?private=query#private", active: true },
      { id: TAB + 1, url: "chrome://settings/" }
    ],
    cdp: (tabId, method, params, sessionId) => pages.cdp(tabId, method, params, sessionId)
  });
  pages.attach(sb);
  t.after(() => { pages.dispose(); sb.dispose(); });
  return { sb, pages, page: pages.page(TAB) };
}

async function recordRpc(sb, type, fields = {}) {
  const id = `recorder-${++nextId}`;
  await sb.deliver({ type, id, recorderId, generation, tabId: TAB, ...fields });
  await waitFor(() => sb.sent.some((frame) => frame.id === id), id);
  return sb.sent.find((frame) => frame.id === id);
}

function control(page, tag, attrs = {}) {
  const el = page.document.createElement(tag);
  el.rect = { left: 100, top: 110, width: 120, height: 20 };
  for (const [key, value] of Object.entries(attrs)) el.setAttribute(key, value);
  page.document.body.appendChild(el);
  return el;
}

const events = (sb) => sb.sent.filter((frame) => frame.type === "recorded_event").map((frame) => frame.event);
const revoked = (sb) => sb.sent.filter((frame) => frame.type === "record_revoked");
const recordInstalls = (page) => page.calls.filter((call) => call?.op === "install" && call.binding === BINDING);

test("record_start and record_stop acknowledge only authenticated commands, install isolated listeners and remove the recording pill", async (t) => {
  const { sb, page } = make(t);
  sb.markReady();
  sb.eval(`state.authState = 'authenticating'; state.ws.onmessage({data: '{"type":"record_start","id":"early","recorderId":"early","generation":5,"tabId":61}'})`);
  assert.equal(sb.callsTo("debugger.attach").length, 0);
  assert.equal(sb.sent.find((frame) => frame.id === "early"), undefined);

  const ack = await recordRpc(sb, "record_start");
  assert.deepEqual(ack, { id: ack.id, type: "record_ack", ok: true, recorderId, generation, tabId: TAB });
  assert.equal(recordInstalls(page).length, 1);
  assert.ok(sb.callsTo("debugger.sendCommand").some(({ args }) =>
    args[1] === "Runtime.addBinding" && args[2].name === BINDING && args[2].executionContextName === "usemac"));
  await waitFor(() => page.text === "Recording skill", "recording pill");
  assert.equal(page.part("human-step").textContent, "Add Human Step");
  assert.equal(page.part("stop").textContent, "Stop");

  assert.equal((await recordRpc(sb, "record_stop")).ok, true);
  await waitFor(() => page.host === null, "removed pill");
  assert.equal(page.document.captureListeners.get("click").size, 0);
  assert.equal(page.bindings.has(BINDING), false);
  assert.deepEqual(revoked(sb), []);
});

test("recording coalesces click, input and change, never reads typed or autofilled values, and ignores untrusted and agent input", async (t) => {
  const { sb, page } = make(t);
  assert.equal((await recordRpc(sb, "record_start")).ok, true);
  const first = control(page, "input", { type: "text", "data-testid": "business-name", name: "business-name" });
  const autofill = control(page, "input", { name: "customer-email", type: "text", autocomplete: "email" });
  const secure = control(page, "input", { id: "passcode", type: "text", autocomplete: "section-login one-time-code" });
  for (const field of [first, autofill, secure]) {
    Object.defineProperty(field, "value", { get: () => { throw new Error("Recorder must not read the value"); } });
  }
  first.dispatch("click");
  first.dispatch("input", { data: "secret typed text" });
  first.dispatch("input", { data: "more typed text" });
  first.dispatch("change");
  autofill.dispatch("input", { data: "private@example.com" });
  autofill.dispatch("change");
  secure.dispatch("change", { data: "729123" });
  autofill.dispatch("change", { isTrusted: false });

  const agent = sb.call("beginTabIndicatorAgentInput", TAB, "pointer");
  autofill.dispatch("click");
  autofill.dispatch("input", { data: "agent text" });
  sb.call("endTabIndicatorAgentInput", TAB, "pointer", agent);
  assert.equal((await recordRpc(sb, "record_stop")).ok, true);

  const recorded = events(sb);
  assert.deepEqual(recorded.map((event) => [event.seq, event.kind, event.target.selector, event.target.isSecureField]), [
    [1, "setValue", '[data-testid="business-name"]', false],
    [2, "setValue", '[name="customer-email"]', false],
    [3, "setValue", "#passcode", true]
  ]);
  assert.ok(recorded.every((event) => !("value" in event.target.match) && event.url === "https://example.com/safe"));
  assert.doesNotMatch(JSON.stringify(recorded), /typed text|private@example.com|729123|agent text/);
});

test("recorded keys are limited to control keys and physical shortcuts, and double/right clicks stay semantic", async (t) => {
  const { sb, page } = make(t);
  assert.equal((await recordRpc(sb, "record_start")).ok, true);
  const button = control(page, "button", { "aria-label": "Save entry" });
  button.dispatch("keydown", { key: "x", code: "KeyX" });
  button.dispatch("keydown", { key: "Enter", code: "Enter" });
  button.dispatch("keydown", { key: "∑", code: "KeyW", altKey: true });
  button.dispatch("keydown", { key: "ř", code: "KeyR", ctrlKey: true, altKey: true, getModifierState: () => true });
  button.dispatch("click");
  button.dispatch("click", { detail: 2 });
  button.dispatch("dblclick", { detail: 2 });
  button.dispatch("contextmenu");
  assert.deepEqual(events(sb).map((event) => [event.kind, event.key, event.modifiers]), [
    ["pressKey", "Enter", []], ["pressKey", "W", ["alt"]], ["doubleClick", undefined, undefined], ["rightClick", undefined, undefined]
  ]);
});

test("a recorder binding with the wrong tab, CDP session, context, document, generation or token is ignored", async (t) => {
  const { sb, page } = make(t);
  assert.equal((await recordRpc(sb, "record_start")).ok, true);
  const { token, documentId } = recordInstalls(page)[0];
  const payload = {
    token, documentId, recorderId, generation, kind: "setValue", targetId: 1,
    target: { selector: "#target", match: { role: "AXTextField", index: 0, value: "forbidden" }, value: "forbidden" },
    value: "forbidden", text: "forbidden"
  };
  const dispatch = (body = {}, { tabId = TAB, sessionId = null, executionContextId = page.world.id } = {}) =>
    sb.debuggerEvent(tabId, "Runtime.bindingCalled", { name: BINDING, executionContextId, payload: JSON.stringify({ ...payload, ...body }) }, sessionId);
  dispatch({ token: "incorrect" });
  dispatch({ documentId: documentId + 1 });
  dispatch({ generation: generation + 1 });
  dispatch({ recorderId: "another" });
  dispatch({}, { tabId: TAB + 1 });
  dispatch({}, { sessionId: "other-target" });
  dispatch({}, { executionContextId: page.world.id + 1 });
  assert.equal(events(sb).length, 0);
  dispatch();
  assert.equal(events(sb).length, 1);
  assert.doesNotMatch(JSON.stringify(events(sb)), /forbidden/);
});

test("semantic locators prefer test attributes, reject generated IDs and never publish @bN, data-usemac-id or match.value", async (t) => {
  const { sb, page } = make(t, (_tab, method, params, pages) => {
    if (method === "Runtime.evaluate" && params.expression.includes('findByUsemacId("@b12"')) {
      return { result: { value: vm.runInContext(params.expression, pages.page(TAB).ensureWorld().context) } };
    }
  });
  const field = control(page, "input", {
    id: "react-select-123456", name: "login", "data-usemac-id": "@b12", "aria-label": "Login"
  });
  field.scrollIntoView = () => {};
  assert.equal((await recordRpc(sb, "record_start")).ok, true);
  field.dispatch("change");
  assert.equal(events(sb)[0].target.selector, '[name="login"]');
  field.setAttribute("data-cy", "sign-in");
  const { response } = await sb.request({
    id: "semantic-step", command: "act", tabId: TAB, returnObservation: false, steps: [{ action: "scrollIntoView", elementId: "@b12" }]
  });
  assert.equal(response.ok, true);
  const step = response.actionResult.stepResults[0];
  assert.equal(step.resolvedElementId, "@b12");
  assert.deepEqual(step.resolvedSemanticTarget, {
    selector: '[data-cy="sign-in"]', match: { role: "AXTextField", title: "Login", exact: true, index: 0 },
    isSecureField: false, paramHint: "login"
  });
  assert.doesNotMatch(JSON.stringify(step.resolvedSemanticTarget), /@b\d|data-usemac-id|"value"/);
});

test("the recording pill is excluded, and Add Human Step drafts without starting a live handoff", async (t) => {
  const { sb, page } = make(t);
  assert.equal((await recordRpc(sb, "record_start")).ok, true);
  await waitFor(() => page.text === "Recording skill", "recording pill");
  page.part("text").dispatch("click");
  page.part("human-step").dispatch("click", { isTrusted: false });
  page.part("human-step").dispatch("click");
  assert.deepEqual(events(sb).map((event) => [event.kind, event.reason]), [["humanStep", "Complete this step manually"]]);
  assert.equal(sb.eval("state.tabSessions.get(61).privateHandoff"), false);
  page.part("stop").dispatch("click");
  assert.equal(revoked(sb).at(-1).reason, "stopped_by_user");
  assert.equal(sb.eval("state.recorder"), null);
});

test("navigation, user debugger detach, private handoff and bridge close revoke recording without reinstalling", async (t) => {
  for (const reason of ["navigation", "canceled_by_user", "human_handoff", "bridge_disconnected"]) {
    const { sb, page, pages } = make(t);
    assert.equal((await recordRpc(sb, "record_start")).ok, true);
    const socket = sb.eval("state.ws");
    if (reason === "navigation") pages.navigate(TAB);
    if (reason === "canceled_by_user") {
      sb.attached.delete(TAB);
      sb.chrome.debugger.onDetach.emit({ tabId: TAB }, reason);
    }
    if (reason === "human_handoff") await sb.deliver({ type: "tab_control", state: reason, tabId: TAB });
    if (reason === "bridge_disconnected") socket.onclose();
    assert.equal(sb.eval("state.recorder"), null);
    if (reason !== "bridge_disconnected") assert.equal(revoked(sb).at(-1).reason, reason);
    const input = control(page, "input", { name: "after-revoke" });
    input.dispatch("change", { data: "not recorded" });
    assert.equal(socket.sentFrames.filter((frame) => frame.type === "recorded_event").length, 0);
    assert.equal(recordInstalls(page).length, 1);
  }
});

test("record_cancel discards uncommitted actions and start is refused on restricted or private tabs", async (t) => {
  const { sb, page } = make(t);
  const blocked = await recordRpc(sb, "record_start", { tabId: TAB + 1 });
  assert.equal(blocked.ok, false);
  assert.equal(blocked.error.code, "RESTRICTED_PAGE");
  assert.equal((await recordRpc(sb, "record_start")).ok, true);
  control(page, "button", { id: "pending" }).dispatch("click");
  assert.equal((await recordRpc(sb, "record_cancel")).ok, true);
  assert.deepEqual(events(sb), []);
  await sb.deliver({ type: "tab_control", state: "human_handoff", tabId: TAB });
  assert.equal((await recordRpc(sb, "record_start")).error.code, "CANCELLED");
});

test("recorded OOPIF events retain the authenticated CDP session and frame identity", async (t) => {
  const { sb, pages, page } = make(t);
  await sb.call("ensureAttached", TAB);
  const child = pages.page(TAB, "child");
  sb.debuggerEvent(TAB, "Target.attachedToTarget", {
    sessionId: "child", targetInfo: { type: "iframe", targetId: child.frameId, url: "https://child.example" }
  });
  assert.equal((await recordRpc(sb, "record_start")).ok, true);
  // Context IDs can collide across CDP targets, but IDs from another target cannot authenticate this frame.
  assert.equal(child.world.id, page.world.id);
  control(child, "input", { name: "child-field" }).dispatch("input", { data: "private" });
  const [event] = events(sb);
  assert.equal(event.cdpSessionId, "child");
  assert.equal(event.frameId, child.frameId);
  assert.equal(event.url, "https://child.example/");
  assert.equal(event.kind, "setValue");
  assert.equal(event.target.selector, '[name="child-field"]');
  sb.debuggerEvent(TAB, "Target.detachedFromTarget", { sessionId: "child" });
  assert.equal(revoked(sb).at(-1).reason, "navigation");
});
