// The extension dials the bridge on 23222 and falls back to the legacy 49222 (apps before 1.4.0 listen only there).
// A port where nothing answers the handshake moves on to the next port at once; only a cycle where every port
// failed waits (backoff, or the key-mismatch pause). docs/BRIDGE-PROTOCOL.md, Transport.
import test from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { createBackgroundSandbox } = require("./support/background-sandbox.cjs");

function withSandbox(t) {
  const sandbox = createBackgroundSandbox({ tabs: [] });
  t.after(() => sandbox.dispose());
  return sandbox;
}

async function waitFor(condition, timeoutMs = 2000) {
  const startedAt = Date.now();
  while (Date.now() - startedAt < timeoutMs) {
    if (condition()) return true;
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  return condition();
}

const socketURL = (sb) => sb.eval("state.ws ? state.ws.url : null");

async function waitForSocket(sb, port) {
  const url = `ws://127.0.0.1:${port}/usemac-bridge`;
  assert.ok(await waitFor(() => socketURL(sb) === url), `expected a socket to ${url}, got ${socketURL(sb)}`);
}

// The socket's connection is refused (nothing listens on the port): Chrome fires close without open.
function refuse(sb) {
  sb.eval("(() => { const ws = state.ws; ws.readyState = WebSocket.CLOSED; ws.onclose(); })()");
}

function open(sb) {
  sb.eval("(() => { const ws = state.ws; ws.readyState = WebSocket.OPEN; ws.onopen(); })()");
}

function deliver(sb, message) {
  sb.eval(`state.ws.onmessage({ data: ${JSON.stringify(JSON.stringify(message))} })`);
}

test("dials 23222 first, then 49222 right away, and backs off only after both refuse", async (t) => {
  const sb = withSandbox(t);
  await waitForSocket(sb, 23222);
  assert.equal(sb.eval("state.reconnectAttempts"), 0);

  refuse(sb);
  await waitForSocket(sb, 49222);
  assert.equal(sb.eval("state.reconnectAttempts"), 0, "moving to the next port is not a backoff step");

  refuse(sb);
  assert.equal(sb.eval("state.ws"), null);
  assert.equal(sb.eval("state.portIndex"), 0, "the next cycle starts at 23222 again");
  assert.equal(sb.eval("state.reconnectAttempts"), 1);
  assert.ok(sb.eval("state.reconnectTimer !== null"), "a backoff reconnect is scheduled");
});

test("the popup shows the port the extension is connected on", async (t) => {
  const sb = withSandbox(t);
  await waitForSocket(sb, 23222);
  assert.equal(sb.eval("bridgeEndpoint(state.connectedPort ?? BRIDGE_PORTS[0])"), "127.0.0.1:23222");

  refuse(sb);
  await waitForSocket(sb, 49222);
  open(sb);
  assert.equal(sb.eval("state.connectedPort"), 49222);
  assert.equal(sb.eval("bridgeEndpoint(state.connectedPort ?? BRIDGE_PORTS[0])"), "127.0.0.1:49222");
});

test("a server that never answers the handshake is dropped and the next port is tried", async (t) => {
  const sb = withSandbox(t);
  sb.eval("state.handshakeTimeoutMs = 30");
  await waitForSocket(sb, 23222);
  open(sb);

  // The handshake timer closes the silent socket; Chrome then fires close.
  assert.ok(await waitFor(() => sb.eval("state.ws.readyState === WebSocket.CLOSED")), "the silent socket was not closed");
  sb.eval("state.ws.onclose()");
  await waitForSocket(sb, 49222);
});

test("after talking to UseMac, a closed socket starts the next cycle at 23222 with a backoff", async (t) => {
  const sb = withSandbox(t);
  sb.eval("state.handshakeTimeoutMs = 30");
  await waitForSocket(sb, 23222);
  refuse(sb);
  await waitForSocket(sb, 49222);
  open(sb);
  deliver(sb, { type: "pairing_required" });

  // It answered, so the handshake timer must not close it.
  await new Promise((resolve) => setTimeout(resolve, 60));
  assert.equal(sb.eval("state.ws.readyState"), 1);
  assert.equal(sb.eval("state.authState"), "unpaired");

  sb.eval("(() => { const ws = state.ws; ws.readyState = WebSocket.CLOSED; ws.onclose(); })()");
  assert.equal(sb.eval("state.ws"), null);
  assert.equal(sb.eval("state.portIndex"), 0);
  assert.ok(sb.eval("state.reconnectTimer !== null"));
  assert.equal(sb.eval("state.reconnectAttempts"), 1, "a session that ended backs off before dialing again");
});

test("a key mismatch on one port still tries the other before pausing", async (t) => {
  const sb = withSandbox(t);
  await waitForSocket(sb, 23222);
  open(sb);
  deliver(sb, { type: "auth_failed" });

  // No 30-second pause yet: the legacy port is dialed at once.
  await waitForSocket(sb, 49222);
  assert.equal(sb.eval("state.authState"), "key_mismatch");
  assert.equal(sb.eval("state.nextReconnectAllowedAt"), 0);

  // Nothing on the legacy port either: now the mismatch pause applies.
  const before = Date.now();
  refuse(sb);
  assert.equal(sb.eval("state.portIndex"), 0);
  assert.ok(sb.eval("state.nextReconnectAllowedAt") >= before + sb.eval("KEY_MISMATCH_RETRY_MS") - 50);
});

test("a manual reconnect starts at 23222", async (t) => {
  const sb = withSandbox(t);
  await waitForSocket(sb, 23222);
  refuse(sb);
  await waitForSocket(sb, 49222);
  sb.eval("connectWS(true)");
  await waitForSocket(sb, 23222);
});
