import assert from "node:assert/strict";

const url = process.argv[2];
if (!url) throw new Error("Usage: node stateful-json-wire.mjs <fixture URL>");

const authorization = "Bearer conformance-test-token";
const common = {
  Accept: "application/json, text/event-stream",
  Authorization: authorization,
};

async function request(method, headers, body) {
  const response = await fetch(url, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(10000),
  });
  const text = await response.text();
  return { response, text };
}

function result({ response, text }, id) {
  assert.equal(response.status, 200, text);
  assert.match(response.headers.get("content-type") ?? "", /^application\/json(?:\s*;|$)/i);
  const message = JSON.parse(text);
  assert.equal(message.jsonrpc, "2.0");
  assert.equal(message.id, id);
  assert.ok(Object.hasOwn(message, "result"));
  assert.ok(!Object.hasOwn(message, "error"));
  return message.result;
}

const initial = await request("POST", {
  ...common,
  "Content-Type": "application/json",
  "X-Conformance-Response-Mode": "json",
}, {
  jsonrpc: "2.0",
  id: "initialize-wire-id",
  method: "initialize",
  params: {
    protocolVersion: "2025-11-25",
    capabilities: {},
    clientInfo: { name: "stateful-json-wire", version: "1.0" },
  },
});
assert.equal(result(initial, "initialize-wire-id").protocolVersion, "2025-11-25");
const session = initial.response.headers.get("mcp-session-id");
assert.ok(session, "initialize must return a session ID");
const sessionHeaders = {
  ...common,
  "Mcp-Session-Id": session,
  "MCP-Protocol-Version": "2025-11-25",
};
const postHeaders = { ...sessionHeaders, "Content-Type": "application/json" };

const initialized = await request("POST", postHeaders, {
  jsonrpc: "2.0", method: "notifications/initialized",
});
assert.equal(initialized.response.status, 202, initialized.text);

const ping = await request("POST", postHeaders, {
  jsonrpc: "2.0", id: "ping-wire-id", method: "ping",
});
assert.deepEqual(result(ping, "ping-wire-id"), {});

const unauthorized = await request("GET", { ...sessionHeaders, Authorization: "Bearer invalid" });
assert.equal(unauthorized.response.status, 401, unauthorized.text);
const get = await request("GET", sessionHeaders);
assert.equal(get.response.status, 405, get.text);
assert.deepEqual(
  (get.response.headers.get("allow") ?? "").split(",").map((method) => method.trim()).sort(),
  ["DELETE", "POST"],
);

const deleted = await request("DELETE", sessionHeaders);
assert.equal(deleted.response.status, 200, deleted.text);
const closed = await request("POST", postHeaders, {
  jsonrpc: "2.0", id: "after-close", method: "ping",
});
assert.equal(closed.response.status, 404, closed.text);
console.log("Stateful JSON wire scenario passed");
