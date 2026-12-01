import test from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";

const { createBackgroundSandbox } = createRequire(import.meta.url)("./support/background-sandbox.cjs");
const url = "https://chromewebstore.google.com/detail/example";
let sequence = 0;

function sandbox(t, options = {}) {
  const sb = createBackgroundSandbox({ tabs: [{ id: 1, active: true, url: "https://example.org/" }], ...options });
  t.after(() => sb.dispose());
  return sb;
}

async function request(sb, command, params) {
  const { response } = await sb.request({ type: "request", id: String(++sequence), command, ...params });
  assert.equal(response.ok, true, JSON.stringify(response.error));
  return response;
}
async function open(sb, taskId, title, extras = {}) {
  return (await request(sb, "open", { url, taskGroup: taskId ? { taskId, title } : undefined, ...extras })).tabId;
}

test("same summary, concurrent tasks and personal groups remain distinct", async t => {
  const title = "Revisar catálogo";
  const sb = sandbox(t, {
    tabs: [{ id: 1, active: true, groupId: 10 }], groups: [{ id: 10, windowId: 1, title }],
    apiDelayMs: api => api === "tabs.group" ? 4 : 0
  });
  const [a,b,c] = await Promise.all([open(sb,"A",title), open(sb,"B",title), open(sb,"A",title)]);
  const groupA = sb.tabs.get(a).groupId;
  assert.equal(sb.groups.get(groupA).title, title);
  assert.equal(sb.tabs.get(c).groupId, groupA);
  assert.notEqual(sb.tabs.get(b).groupId, groupA);
  assert.notEqual(groupA, 10);
  await request(sb, "close_owned_tabs", { closeTabIds: [a,c], releaseTabIds: [c] });
  assert.ok(!sb.groups.has(groupA));
  assert.ok(!sb.savedGroups.has(groupA));
  assert.ok(!sb.tabs.has(a));
  assert.equal(sb.tabs.get(c).groupId, -1);
  assert.ok(sb.groups.has(sb.tabs.get(b).groupId));
  assert.equal(sb.tabs.get(1).groupId, 10);
});

test("same task in another window uses a separate group and a worker restart remembers groups", async t => {
  const first = sandbox(t);
  const a = await open(first, "A", "Revisar pedido");
  const b = await open(first, "A", "Revisar pedido", { newWindow: true });
  assert.notEqual(first.tabs.get(a).groupId, first.tabs.get(b).groupId);
  const cold = sandbox(t, { session: first.session, tabs: [...first.tabs.values()],
                            windows: [...first.windows.values()], groups: [...first.groups.values()] });
  const c = await open(cold, "A", "Revisar pedido");
  assert.equal(cold.tabs.get(c).groupId, first.tabs.get(a).groupId);
});

test("cleanup preserves a renamed group and releases a visible result and manually added tab", async t => {
  const sb = sandbox(t);
  const a = await open(sb, "A", "Pesquisa");
  await sb.chrome.tabGroups.update(sb.tabs.get(a).groupId, { title: "Meu grupo" });
  const b = await open(sb, "B", "Entrega", { activate: true });
  const groupB = sb.tabs.get(b).groupId;
  await sb.chrome.tabs.group({ groupId: groupB, tabIds: [1] });
  await request(sb, "close_owned_tabs", { closeTabIds: [a,b] });
  assert.equal(sb.groups.get(sb.tabs.get(a).groupId).title, "Meu grupo");
  assert.equal(sb.tabs.get(b).groupId, -1);
  assert.equal(sb.tabs.get(1).groupId, -1);
  assert.ok(!sb.groups.has(groupB));
});

test("unscoped opens use the hostname and explicitly accessed personal tabs stay in place", async t => {
  const sb = sandbox(t);
  const a = await open(sb);
  const b = await open(sb);
  assert.equal(sb.groups.get(sb.tabs.get(a).groupId).title, new URL(url).hostname);
  assert.notEqual(sb.tabs.get(a).groupId, sb.tabs.get(b).groupId);
  await request(sb, "observe", { tabId: 1 });
  assert.equal(sb.tabs.get(1).groupId, -1);
});
