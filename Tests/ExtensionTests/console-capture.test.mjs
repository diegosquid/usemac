import assert from "node:assert/strict";
import test from "node:test";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox } = require("./support/background-sandbox.cjs");
const TAB = 40;
const URL = "https://trusted.example/test";
let id = 0;

function make(t, cdp) {
  const sb = createBackgroundSandbox({ tabs: [{ id: TAB, url: URL }], cdp });
  t.after(() => sb.dispose());
  sb.markReady();
  return sb;
}

async function extract(sb, fields = {}) {
  const { response } = await sb.request({ id: ++id, command: "extract", mode: "console", tabId: TAB, ...fields });
  assert.equal(response.ok, true, JSON.stringify(response.error));
  const result = response.extractResult;
  return { ...JSON.parse(result.jsonResult), rowCount: result.rowCount, chars: result.jsonResult.length };
}

function log(sb, value, type = "error", childId = null) {
  sb.debuggerEvent(TAB, "Runtime.consoleAPICalled", { type, args: [{ type: "string", value }] }, childId);
}

test("console enables Log on top and child targets and derives provenance from CDP target URLs", async (t) => {
  const sb = make(t, (_, method, _params, sid) => {
    if (sid && method === "Log.enable") throw new Error("Unsupported on this Chrome");
  });
  await sb.call("ensureAttached", TAB);
  sb.debuggerEvent(TAB, "Target.attachedToTarget", {
    sessionId: "oop", targetInfo: { type: "iframe", url: "https://iframe.example/inside" }
  });
  await sb.eval('state.tabSessions.get(40).childTargets.get("oop").initPromise');
  const enables = sb.callsTo("debugger.sendCommand").filter(({ args }) => args[1] === "Log.enable");
  assert.deepEqual(enables.map(({ args }) => args[3] || null), [null, "oop"]);

  sb.debuggerEvent(TAB, "Runtime.consoleAPICalled", {
    type: "warning", args: [{ value: "top" }, { className: "Object", preview: { properties: [{ name: "state", value: "ready" }] } }],
    stackTrace: { callFrames: Array.from({ length: 4 }, () => ({ url: "https://spoof.example/code", functionName: "warn" })) }
  });
  sb.debuggerEvent(TAB, "Runtime.exceptionThrown", {
    exceptionDetails: { exception: { description: "TypeError: child threw" }, url: "https://attacker.example" }
  }, "oop");
  sb.debuggerEvent(TAB, "Log.entryAdded", { entry: { source: "network", text: "404", level: "error" } });
  sb.debuggerEvent(TAB, "Log.entryAdded", { entry: { source: "security", text: "mixed content", level: "verbose" } });
  log(sb, "unknown child", "error", "unknown");

  const { entries, rowCount } = await extract(sb);
  assert.equal(rowCount, 3);
  assert.deepEqual(entries.map((e) => [e.seq, e.level, e.source, e.frameOrigin, e.isOOPIF]), [
    [1, "warn", "console.warning", "https://trusted.example", false],
    [2, "error", "exception", "https://iframe.example", true],
    [3, "debug", "log", "https://trusted.example", false]
  ]);
  assert.match(entries[0].text, /Object \{state: ready\}/);
  assert.equal(entries[0].stack.split("\n").length, 3);
  assert.equal(entries[0].url, "https://spoof.example/code");
  assert.equal(entries[1].text, "TypeError: child threw");
  assert.equal(sb.callsTo("debugger.sendCommand").filter(({ args }) => args[1] === "Runtime.callFunctionOn").length, 0);
});

test("console filters by level and case-insensitive content or provenance and prunes oldest entries to maxChars", async (t) => {
  const sb = make(t);
  await sb.call("ensureAttached", TAB);
  log(sb, "duplicate text");
  sb.debuggerEvent(TAB, "Log.entryAdded", { entry: { source: "javascript", level: "error", text: " duplicate   text " } });
  log(sb, "a second error");
  log(sb, "other", "info");
  log(sb, "newest error");
  const all = await extract(sb);
  assert.equal(all.repeatedCount, 1);
  const maxChars = JSON.stringify({ entries: [all.entries[1], all.entries[3]], droppedCount: 0, repeatedCount: 1 }).length;
  const { entries, chars, rowCount } = await extract(sb, { level: "ERROR", urlFilter: "TRUSTED.Example", maxChars });
  assert.ok(chars <= maxChars);
  assert.equal(rowCount, 2);
  assert.deepEqual(entries.map((entry) => entry.text), ["a second error", "newest error"]);
  assert.equal((await extract(sb, { urlFilter: "DUPLICATE" })).rowCount, 1);
});

test("console caps event and byte floods before inspecting any further RemoteObjects", async (t) => {
  for (const text of ["a", "🚀".repeat(250)]) {
    const sb = make(t);
    await sb.call("ensureAttached", TAB);
    let reads = 0;
    for (let i = 0; i < 10_000; i++) {
      sb.debuggerEvent(TAB, "Runtime.consoleAPICalled", {
        type: "info", get args() { reads++; return [{ value: text }]; }
      });
    }
    const result = await extract(sb);
    assert.equal(result.rowCount, 1);
    assert.ok(result.droppedCount >= 9800);
    assert.equal(reads <= 200, true);
    if (text.length > 1) assert.ok(reads < 100, "UTF-8 byte budget trips before the event limit");
  }
});

test("console resets the document ring but reports only errors from the open or act operation across redirects", async (t) => {
  let sb;
  sb = make(t, (tabId, method, params) => {
    if (method === "Runtime.evaluate" && /^location\.replace/.test(params?.expression)) {
      sb.debuggerEvent(tabId, "Runtime.exceptionThrown", { exceptionDetails: { text: "new tab boot" } });
    }
    if (method === "Input.dispatchKeyEvent" && params.type === "keyDown") {
      log(sb, "during act");
      sb.debuggerEvent(TAB, "Page.frameNavigated", { frame: { id: "top", loaderId: "new", url: URL + "/redirect" } });
      log(sb, "after redirect");
    }
  });
  await sb.call("ensureAttached", TAB);
  sb.eval('state.tabSessions.get(40).topLoaderId = "previous"');
  log(sb, "before act");
  const { response } = await sb.request({
    id: ++id, command: "act", tabId: TAB, returnObservation: false, steps: [{ action: "pressKey", key: "Enter" }]
  });
  assert.deepEqual(response.actionResult?.consoleErrors, ["[console.error] during act", "[console.error] after redirect"]);
  assert.deepEqual((await extract(sb)).entries.map((entry) => [entry.text, entry.documentId]), [["after redirect", 2]]);

  const openResult = await sb.request({ id: ++id, command: "open", url: URL + "/opened" });
  assert.equal(openResult.response.ok, true);
  assert.deepEqual(openResult.response.actionResult?.consoleErrors, ["[exception] new tab boot"]);
});

test("entering private handoff clears buffered console and does not inspect or record private events", async (t) => {
  const sb = make(t);
  await sb.call("ensureAttached", TAB);
  log(sb, "before handoff");
  await sb.deliver({ type: "tab_control", state: "human_handoff", tabId: TAB });
  sb.debuggerEvent(TAB, "Runtime.consoleAPICalled", { get args() { throw new Error("private console accessed"); } });
  assert.equal(sb.eval("state.tabSessions.get(40).consoleErrors.length"), 0);
  assert.equal(sb.eval("state.tabSessions.get(40).consoleRing.length"), 0);
  await sb.deliver({ type: "tab_control", state: "handoff_ended", tabId: TAB });
  log(sb, "after handoff", "info");
  assert.deepEqual((await extract(sb)).entries.map((entry) => entry.text), ["after handoff"]);
});
