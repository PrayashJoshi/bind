// RPC checks for providers/custom/save and providers/custom/delete.
// Spawns the built backend/dist/bind-backend binary against a temp data dir.
// Run after `bun run build`.
import { spawn } from "node:child_process";
import { mkdtempSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const binaryPath = join(root, "dist", "bind-backend");
const promptsDir = join(root, "prompts");
const dataDir = mkdtempSync(join(tmpdir(), "bind-custom-rpc-test-"));
const modelsPath = join(dataDir, "models.json");
const credentialsPath = join(dataDir, "credentials.json");
const GATEWAY = "https://api.gateway.test/v1";
const KEY_PRIMARY = "test-key-primary-0001";
const KEY_BACKUP = "test-key-backup-0002";

const child = spawn(
  binaryPath,
  ["--data-dir", dataDir, "--chats-dir", join(dataDir, "chats"), "--prompts", promptsDir],
  { stdio: ["pipe", "pipe", "pipe"] },
);
let buffer = "";
let nextId = 1;
const waiting = new Map();
child.stdout.on("data", (chunk) => {
  buffer += chunk;
  let i;
  while ((i = buffer.indexOf("\n")) >= 0) {
    const line = buffer.slice(0, i);
    buffer = buffer.slice(i + 1);
    if (!line.trim()) continue;
    const msg = JSON.parse(line);
    if (msg.id != null && waiting.has(msg.id)) {
      waiting.get(msg.id)(msg);
      waiting.delete(msg.id);
    }
  }
});
child.stderr.on("data", () => {});

function call(method, params = {}) {
  return new Promise((resolve) => {
    const id = nextId++;
    waiting.set(id, resolve);
    child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
  });
}

let failures = 0;
async function check(label, fn) {
  try {
    await fn();
    console.log(`ok   ${label}`);
  } catch (err) {
    failures++;
    console.error(`FAIL ${label}\n     ${err.message}`);
  }
}

const gatewayModels = ["deepseek-v4-flash", "glm-5.3-flash"];

await check("saves a provider and returns its id", async () => {
  const r = await call("providers/custom/save", {
    name: "Gateway",
    baseUrl: GATEWAY,
    models: gatewayModels,
    apiKey: KEY_PRIMARY,
  });
  assert.equal(r.error, undefined);
  assert.deepEqual(r.result, { id: "gateway" });
});

await check("the provider lists as custom, configured, with its models", async () => {
  const r = await call("providers/list");
  const p = r.result.providers.find((x) => x.id === "gateway");
  assert.ok(p, "gateway is listed");
  assert.equal(p.custom, true);
  assert.equal(p.auth.configured, true);
  assert.deepEqual(p.models.map((m) => m.id), gatewayModels);
});

await check("a second key is kept under its own provider (two providers, two keys)", async () => {
  const r = await call("providers/custom/save", {
    name: "Gateway Backup",
    baseUrl: GATEWAY,
    models: gatewayModels,
    apiKey: KEY_BACKUP,
  });
  assert.deepEqual(r.result, { id: "gateway-backup" });
});

await check("a name that already exists is refused, and nothing is replaced", async () => {
  const before = readFileSync(modelsPath, "utf8");
  const r = await call("providers/custom/save", {
    name: "Gateway",
    baseUrl: "https://other.test/v1",
    models: ["m"],
  });
  assert.equal(r.error?.code, -32602);
  assert.match(r.error.message, /already exists/);
  assert.equal(readFileSync(modelsPath, "utf8"), before);
});

await check("a built-in provider name is refused", async () => {
  const r = await call("providers/custom/save", {
    name: "OpenAI",
    baseUrl: "https://x.test/v1",
    models: ["m"],
  });
  assert.equal(r.error?.code, -32602);
  assert.match(r.error.message, /built-in/);
});

await check("a name with no letters or digits is refused in plain words", async () => {
  const r = await call("providers/custom/save", { name: "!!!", baseUrl: "https://x.test/v1", models: ["m"] });
  assert.match(r.error.message, /letters or numbers/);
});

await check("a non-http(s) base URL is refused", async () => {
  for (const baseUrl of ["file:///etc/passwd", "javascript:alert(1)", "api.example.com"]) {
    const r = await call("providers/custom/save", { name: "Bad URL", baseUrl, models: ["m"] });
    assert.equal(r.error?.code, -32602, `accepted ${baseUrl}`);
  }
});

await check("the key never appears in models.json", async () => {
  const text = readFileSync(modelsPath, "utf8");
  assert.equal(text.includes(KEY_PRIMARY), false);
  assert.equal(text.includes(KEY_BACKUP), false);
  assert.equal(text.includes("apiKey"), false);
});

await check("the key is in credentials.json, which is 0600", async () => {
  assert.equal(readFileSync(credentialsPath, "utf8").includes(KEY_PRIMARY), true);
  assert.equal(statSync(credentialsPath).mode & 0o777, 0o600);
});

await check("delete removes the provider and its stored key", async () => {
  await call("providers/custom/save", { name: "Temp", baseUrl: "https://x.test/v1", models: ["m"], apiKey: "temp-key-0003" });
  const r = await call("providers/custom/delete", { id: "temp" });
  assert.deepEqual(r.result, {});
  assert.equal(readFileSync(modelsPath, "utf8").includes('"temp"'), false);
  assert.equal(readFileSync(credentialsPath, "utf8").includes("temp-key-0003"), false);
});

await check("delete refuses a built-in provider", async () => {
  const r = await call("providers/custom/delete", { id: "openai" });
  assert.equal(r.error?.code, -32602);
});

await check("delete leaves the other custom provider untouched", async () => {
  const r = await call("providers/list");
  assert.deepEqual(
    r.result.providers.filter((x) => x.custom).map((x) => x.id).sort(),
    ["gateway", "gateway-backup"],
  );
});

// Broken-file cases run last: they overwrite models.json.
await check("a broken models.json is refused, and the file is left as it was", async () => {
  const broken = '{ "providers": { "other": ';
  writeFileSync(modelsPath, broken);
  const r = await call("providers/custom/save", { name: "Fresh", baseUrl: "https://x.test/v1", models: ["m"] });
  assert.equal(r.error?.code, -32602);
  assert.match(r.error.message, /not valid JSON/);
  assert.equal(readFileSync(modelsPath, "utf8"), broken);
});

await check("a taken id is refused even when its entry in the file is invalid", async () => {
  writeFileSync(modelsPath, JSON.stringify({ providers: { fresh: { models: "not-a-list" } } }));
  const r = await call("providers/custom/save", { name: "Fresh", baseUrl: "https://x.test/v1", models: ["m"] });
  assert.match(r.error.message, /already exists/);
});

child.stdin.end();
await new Promise((resolve) => child.on("exit", resolve));

if (failures > 0) {
  console.error(`\n${failures} custom provider RPC check(s) failed`);
  process.exit(1);
}
console.log("\nAll custom provider RPC checks passed.");
