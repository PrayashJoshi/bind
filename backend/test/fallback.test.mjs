// Backup keys and the fallback model, against the compiled binary and a mock provider.
// Run after `bun run build`.
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { mkdtempSync, readFileSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const binary = join(root, "dist", "bind-backend");
const base = mkdtempSync(join(tmpdir(), "bind-fallback-test-"));
const dataDir = join(base, "data");
const chatsDir = join(base, "chats");

let failures = 0;
const assert = (cond, label) => {
  if (cond) console.log(`ok   ${label}`);
  else {
    failures++;
    console.error(`FAIL ${label}`);
  }
};

// The mock decides by key first, then by model.
const requests = [];
const mock = createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    if (req.method === "GET") {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ data: [] }));
      return;
    }
    const parsed = JSON.parse(body);
    const key = (req.headers.authorization ?? "").replace("Bearer ", "");
    requests.push({ key, model: parsed.model, messages: parsed.messages });
    const refuse = (status, message) => {
      // retry-after keeps the OpenAI client and pi from waiting seconds in a test.
      res.writeHead(status, { "content-type": "application/json", "retry-after-ms": "1" });
      res.end(JSON.stringify({ error: { message } }));
    };
    if (key === "") return refuse(403, "No API key was sent");
    if (key.startsWith("limited")) return refuse(429, "Rate limit exceeded");
    if (key.startsWith("revoked")) return refuse(401, "Invalid API key");
    if (parsed.model.startsWith("broken")) return refuse(503, "Service unavailable");

    res.writeHead(200, { "content-type": "text/event-stream" });
    const send = (delta, finish = null) =>
      res.write(`data: ${JSON.stringify({ id: "m", object: "chat.completion.chunk", created: 1, model: parsed.model, choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`);
    const askedForTool = parsed.model === "tool-user" && !parsed.messages.some((m) => m.role === "tool");
    if (askedForTool) {
      send({ role: "assistant", tool_calls: [{ index: 0, id: "call-1", type: "function", function: { name: "get_time", arguments: "{}" } }] });
      send({}, "tool_calls");
    } else {
      send({ role: "assistant", content: `answer from ${parsed.model}` });
      send({}, "stop");
    }
    res.write("data: [DONE]\n\n");
    res.end();
  });
});
await new Promise((r) => mock.listen(0, "127.0.0.1", r));
const url = `http://127.0.0.1:${mock.address().port}/v1`;

const child = spawn(binary, ["--data-dir", dataDir, "--chats-dir", chatsDir, "--prompts", join(root, "prompts")], {
  stdio: ["pipe", "pipe", "pipe"],
  env: { PATH: "/usr/bin:/bin", HOME: base, PI_OFFLINE: "1", PI_TELEMETRY: "0" },
});
child.stderr.on("data", () => {});
const events = [];
const waiters = new Set();
let buffer = "";
const write = (o) => child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", ...o })}\n`);
child.stdout.on("data", (chunk) => {
  buffer += chunk;
  let i;
  while ((i = buffer.indexOf("\n")) >= 0) {
    const line = buffer.slice(0, i);
    buffer = buffer.slice(i + 1);
    if (!line.trim()) continue;
    const message = JSON.parse(line);
    events.push(message);
    if (message.method === "tool/execute") write({ id: message.id, result: { content: "noon", isError: false } });
    for (const waiter of waiters) waiter();
  }
});

let nextId = 0;
function call(method, params = {}, id = `r${++nextId}`) {
  write({ id, method, params });
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`timeout: ${method} ${id}`)), 30_000);
    const check = () => {
      const found = events.find((e) => e.id === id && e.method === undefined);
      if (!found) return;
      clearTimeout(timer);
      waiters.delete(check);
      resolve(found);
    };
    waiters.add(check);
    check();
  });
}
const notes = (id, method) => events.filter((e) => e.method === method && e.params?.token === id).map((e) => e.params);
const text = (id) => notes(id, "chat/delta").map((n) => n.text).join("");
const lines = (session) => readFileSync(join(chatsDir, `${session}.jsonl`), "utf8").trim().split("\n").map((l) => JSON.parse(l));
const credentials = () => JSON.parse(readFileSync(join(dataDir, "credentials.json"), "utf8"));
const provider = async (id) => (await call("providers/list")).result.providers.find((p) => p.id === id);

/** Sends one chat message and returns the response with the requests it caused. */
async function chat(id, session, providerId, model, said, extra = {}) {
  const from = requests.length;
  const response = await call(
    "chat/send",
    {
      providerId,
      model,
      sessionId: session,
      system: "S",
      user: { role: "user", content: [{ type: "text", text: said }], timestamp: Date.now() },
      tools: [{ name: "get_time", description: "time", inputSchema: { type: "object", properties: {} } }],
      ...extra,
    },
    id,
  );
  return { response, sent: requests.slice(from), keys: requests.slice(from).map((r) => r.key) };
}

try {
  // --- A custom provider with no key yet ---
  const made = await call("providers/custom/save", { name: "Keys", baseUrl: url, models: ["m1"] });
  assert(made.result?.id === "keys", "a custom provider saves with no key yet");
  const fresh = await provider("keys");
  assert(fresh?.custom === true && fresh.models.length === 1, "it lists as custom, with its model");
  assert(fresh?.auth.hasStoredKey === false && fresh?.auth.hasBackupKey === false, "it starts with no keys");

  // --- Storing two keys ---
  const early = await call("credentials/set", { providerId: "keys", apiKey: "spare-0", slot: "backup" });
  assert(/main API key/.test(early.error?.message ?? ""), "a backup needs a main key first");
  await call("credentials/set", { providerId: "keys", apiKey: "main-1" });
  const same = await call("credentials/set", { providerId: "keys", apiKey: "main-1", slot: "backup" });
  assert(same.error !== undefined, "a backup equal to the main key is refused");
  await call("credentials/set", { providerId: "keys", apiKey: "spare-1", slot: "backup" });
  await call("credentials/set", { providerId: "keys", apiKey: "main-2" });
  let listed = await provider("keys");
  assert(listed.auth.hasStoredKey && listed.auth.hasBackupKey, "replacing the main key keeps the backup");
  await call("credentials/delete", { providerId: "keys", slot: "backup" });
  listed = await provider("keys");
  assert(listed.auth.hasStoredKey && !listed.auth.hasBackupKey, "removing the backup keeps the main key");
  await call("credentials/set", { providerId: "keys", apiKey: "spare-1", slot: "backup" });
  await call("credentials/delete", { providerId: "keys" });
  assert(credentials().keys === undefined, "removing the main key removes both");
  assert((statSync(join(dataDir, "credentials.json")).mode & 0o777) === 0o600, "the credential file stays 0600");

  // --- Providers for the request tests ---
  const save = (name, models, apiKey, backupApiKey) =>
    call("providers/custom/save", { name, baseUrl: url, models, apiKey, ...(backupApiKey ? { backupApiKey } : {}) });
  assert((await save("Limited", ["m1"], "limited-a", "good-a")).result?.id === "limited", "a custom provider saves with two keys");
  await save("Revoked", ["m1"], "revoked-b", "good-b");
  await save("Failing", ["broken-c"], "good-c", "unused-c");
  await save("Spare", ["spare-model", "tool-user", "broken-too"], "good-d");
  await save("Dead", ["m1"], "revoked-e");

  // --- Backup key ---
  let run = await chat("k1", "limit", "limited", "m1", "hello");
  assert(run.response.result?.stopReason === "stop", "a rate-limited main key still gets a reply");
  assert(run.keys.join() === "limited-a,good-a", `main key first, then the backup (${run.keys})`);
  assert(notes("k1", "chat/retry").length === 0, "the switch is invisible to the chat");
  assert(!lines("limit").some((e) => e.message?.stopReason === "error"), "no failure is saved");
  run = await chat("k2", "limit", "limited", "m1", "again");
  assert(run.keys.join() === "good-a", `the backup goes first for a while (${run.keys})`);
  run = await chat("k3", "revoked", "revoked", "m1", "hello");
  assert(run.keys.join() === "revoked-b,good-b" && run.response.result?.stopReason === "stop", "a refused key switches too");
  run = await chat("k4", "failing", "failing", "broken-c", "hello");
  assert(run.keys.every((k) => k === "good-c"), `a server error doesn't touch the backup (${run.keys})`);
  assert(run.response.error !== undefined, "with no fallback the failure surfaces");

  const completion = await call("complete", { providerId: "revoked", model: "m1", prompt: "hi" });
  assert(completion.result?.text === "answer from m1", "background completions use the backup too");

  // --- Fallback model ---
  const spare = { fallback: { providerId: "spare", model: "spare-model" } };
  run = await chat("f1", "fall", "failing", "broken-c", "first question", spare);
  assert(run.response.result?.stopReason === "stop", "the fallback answers when the model keeps failing");
  assert(text("f1") === "answer from spare-model", "its text reaches the shell");
  assert(run.sent.map((r) => r.model).join() === "broken-c,broken-c,spare-model", `one retry, then the fallback (${run.sent.map((r) => r.model)})`);
  const announced = notes("f1", "chat/fallback")[0];
  assert(announced?.providerId === "spare" && /was unavailable\. Switched to spare-model\./.test(announced.note), `the shell is told which model answered (${announced?.note})`);
  const file = lines("fall");
  const said = file.filter((e) => e.type === "message" && e.message.role === "user");
  assert(said.length === 1, "the user's message is saved once");
  const reply = file.find((e) => e.type === "message" && e.message.role === "assistant" && e.message.stopReason === "stop");
  assert(file.some((e) => e.customType === "bind.display" && e.data.targetId === reply?.id && e.data.metadata?.modelNote === announced?.note), "the note is saved with the reply");

  run = await chat("f2", "fall", "spare", "spare-model", "second question");
  const history = run.sent[0].messages.filter((m) => m.role !== "system" && m.role !== "developer");
  assert(history.map((m) => m.role).join() === "user,assistant,user", `the failed reply is not sent again (${history.map((m) => m.role)})`);

  run = await chat("f3", "auth", "dead", "m1", "hello", spare);
  assert(run.sent.map((r) => r.model).join() === "m1,spare-model", `a refused key falls back without retrying (${run.sent.map((r) => r.model)})`);
  assert(/refused the sign-in or API key/.test(notes("f3", "chat/fallback")[0]?.note ?? ""), "the note says why");

  run = await chat("f4", "tools", "dead", "m1", "what time is it", { fallback: { providerId: "spare", model: "tool-user" } });
  assert(run.response.result?.stopReason === "stop" && text("f4") === "answer from tool-user", "the fallback finishes a tool loop");
  assert(lines("tools").some((e) => e.type === "message" && e.message.role === "toolResult"), "its tool result is saved");

  run = await chat("f5", "both", "dead", "m1", "hello", { fallback: { providerId: "spare", model: "broken-too" } });
  assert(/The fallback model also failed/.test(run.response.error?.message ?? ""), `both failing is reported (${run.response.error?.message})`);

  run = await chat("f6", "fine", "spare", "spare-model", "hello", { fallback: { providerId: "dead", model: "m1" } });
  assert(run.sent.length === 1 && notes("f6", "chat/fallback").length === 0, "a working model never touches the fallback");

  run = await chat("f7", "gone", "spare", "spare-model", "hello", { fallback: { providerId: "no-such", model: "m" } });
  assert(run.response.result?.stopReason === "stop", "a missing fallback doesn't stop the default model");

  run = await chat("f8", "unsigned", "dead", "m1", "hello", { fallback: { providerId: "keys", model: "m1" } });
  assert(/401/.test(run.response.error?.message ?? ""), `a fallback with no key leaves the first error (${run.response.error?.message})`);
} catch (err) {
  failures++;
  console.error(`FAIL unexpected: ${err.stack ?? err.message}`);
} finally {
  child.stdin.end();
  mock.close();
}
await new Promise((r) => child.on("exit", r));
console.log(failures === 0 ? "\nAll fallback tests passed." : `\n${failures} failure(s).`);
process.exit(failures === 0 ? 0 : 1);
