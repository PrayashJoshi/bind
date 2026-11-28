// The contained pi session: what it can reach, its tools and skills, compaction, the follow-up
// queue, and the per-send response limit. Runs the compiled binary against a mock provider.
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const binary = join(root, "dist", "bind-backend");
const base = mkdtempSync(join(tmpdir(), "bind-harness-test-"));
let failures = 0;
const assert = (cond, label) => {
  if (cond) console.log(`ok   ${label}`);
  else {
    failures++;
    console.error(`FAIL ${label}`);
  }
};

const requests = [];
let droppedOnce = false;
let malformedOnce = false;
let lastResponseEnd = 0;
const toolLatencies = [];
const mock = createServer((req, res) => {
  if (req.method === "GET") {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ data: [{ id: "small" }] }));
    return;
  }
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    const parsed = JSON.parse(body);
    requests.push(parsed);
    const refuse = (message) => {
      res.writeHead(400, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message } }));
    };
    if (body.includes("FAIL_HARD") && !body.includes("second question")) {
      setTimeout(() => refuse("bad request"), 600);
      return;
    }
    if (body.includes("DROP_ONCE") && !droppedOnce) {
      droppedOnce = true;
      refuse("Incomplete JSON segment at the end");
      return;
    }
    if (body.includes("MALFORMED_ONCE") && !malformedOnce) {
      malformedOnce = true;
      refuse("Unhandled stop reason: MALFORMED_RESPONSE");
      return;
    }
    res.writeHead(200, { "content-type": "text/event-stream" });
    const chunk =(delta, finish = null) =>
      `data: ${JSON.stringify({ id: "m", object: "chat.completion.chunk", created: 1, model: parsed.model, choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
    const finish = (delta, reason) => {
      res.write(chunk(delta));
      res.write(chunk({}, reason));
      // A nearly full window on the small model, so the harness has a reason to compact.
      const promptTokens = parsed.model === "small" ? 2900 : 100;
      res.write(`data: ${JSON.stringify({ id: "m", object: "chat.completion.chunk", created: 1, model: parsed.model, choices: [], usage: { prompt_tokens: promptTokens, completion_tokens: 10, total_tokens: promptTokens + 10 } })}\n\n`);
      res.write("data: [DONE]\n\n");
      res.end();
      lastResponseEnd = performance.now();
    };
    if (body.includes("ENDLESS")) {
      finish({ role: "assistant", tool_calls: [{ index: 0, id: `c${requests.length}`, type: "function", function: { name: "get_time", arguments: "{}" } }] }, "tool_calls");
    } else if (body.includes("HOLD_OPEN") && !body.includes("released")) {
      res.write(chunk({ role: "assistant", content: "first answer" }));
      setTimeout(() => finish({ content: "." }, "stop"), 400);
    } else {
      finish({ role: "assistant", content: `reply ${requests.length}` }, "stop");
    }
  });
});
await new Promise((r) => mock.listen(0, "127.0.0.1", r));
const port = mock.address().port;

// A home full of things pi would normally pick up.
const home = join(base, "home");
const parent = join(base, "parent");
const cwd = join(parent, "cwd");
const skills = join(base, "skills");
const dataDir = join(base, "agent");
const chatsDir = join(base, "chats");
for (const d of [join(home, ".pi/agent"), join(home, ".agents/skills/decoy"), cwd, join(skills, "good"), join(skills, "nodesc"), dataDir]) {
  mkdirSync(d, { recursive: true });
}
writeFileSync(join(home, ".pi/agent/AGENTS.md"), "DECOY_PI_AGENTS");
writeFileSync(join(home, ".agents/skills/decoy/SKILL.md"), "---\nname: decoy\ndescription: DECOY_SKILL\n---\nx\n");
writeFileSync(join(parent, "CLAUDE.md"), "DECOY_CLAUDE");
writeFileSync(join(cwd, "AGENTS.md"), "DECOY_CWD");
writeFileSync(join(skills, "good/SKILL.md"), "---\nname: good\ndescription: GOOD_SKILL_DESCRIPTION\n---\nBody\n");
writeFileSync(join(skills, "nodesc/SKILL.md"), "---\nname: nodesc\n---\nNO_DESCRIPTION_SKILL\n");
writeFileSync(
  join(dataDir, "models.json"),
  JSON.stringify({
    providers: {
      mock: {
        name: "Mock",
        baseUrl: `http://127.0.0.1:${port}/v1`,
        api: "openai-completions",
        apiKey: "k",
        models: [
          { id: "large", contextWindow: 200000, maxTokens: 4000 },
          { id: "small", contextWindow: 3000, maxTokens: 500 },
        ],
      },
    },
  }),
);

function snapshot(dir) {
  const out = {};
  const walk = (d) => {
    for (const name of readdirSync(d)) {
      const p = join(d, name);
      const s = statSync(p);
      out[p] = s.isDirectory() ? "dir" : `${s.size}:${s.mtimeMs}`;
      if (s.isDirectory()) walk(p);
    }
  };
  walk(dir);
  return JSON.stringify(out);
}
const homeBefore = snapshot(home);
const parentBefore = snapshot(parent);

const child = spawn(binary, ["--data-dir", dataDir, "--chats-dir", chatsDir, "--skills", skills], {
  cwd,
  stdio: ["pipe", "pipe", "pipe"],
  env: { PATH: "/usr/bin:/bin", HOME: home, PI_CODING_AGENT_DIR: join(dataDir, "harness"), PI_OFFLINE: "1", PI_TELEMETRY: "0" },
});
child.stderr.on("data", (d) => process.stderr.write(`  [stderr] ${d}`));
const events = [];
const waiters = new Set();
let buf = "";
child.stdout.on("data", (d) => {
  buf += d.toString("utf8");
  let nl;
  while ((nl = buf.indexOf("\n")) !== -1) {
    const line = buf.slice(0, nl);
    buf = buf.slice(nl + 1);
    if (!line.trim()) continue;
    const e = JSON.parse(line);
    events.push(e);
    if (e.method === "tool/execute") toolLatencies.push(performance.now() - lastResponseEnd);
    if (e.method === "tool/execute") send({ id: e.id, result: { content: "tool result", isError: false } });
    for (const w of waiters) w();
  }
});
const send = (o) => child.stdin.write(JSON.stringify({ jsonrpc: "2.0", ...o }) + "\n");
const until = (pred, label) =>
  new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`timeout: ${label}`)), 20000);
    const check = () => {
      const found = events.find(pred);
      if (found) {
        clearTimeout(timer);
        waiters.delete(check);
        resolve(found);
      }
    };
    waiters.add(check);
    check();
  });
const result = async (id) => {
  const e = await until((x) => x.id === id && (x.result !== undefined || x.error !== undefined), id);
  if (e.error) throw new Error(`${id}: ${e.error.message}`);
  return e.result;
};
const notes = (id, method) => events.filter((e) => e.method === method && e.params?.token === id).map((e) => e.params);
const user = (text) => ({ role: "user", content: [{ type: "text", text }], timestamp: Date.now() });
const chat = (id, sessionId, text, extra = {}) =>
  send({ id, method: "chat/send", params: { providerId: "mock", model: "large", sessionId, system: "BIND_SYSTEM", user: user(text), tools: [{ name: "get_time", description: "time", inputSchema: { type: "object", properties: {} } }, { name: "read", description: "read", inputSchema: { type: "object", properties: {} } }], ...extra } });
const allText = (r) => JSON.stringify(r.messages);
const lines = (id) => readFileSync(join(chatsDir, `${id}.jsonl`), "utf8").trim().split("\n").map((l) => JSON.parse(l));

try {
  send({ id: "p", method: "providers/list", params: {} });
  await result("p");

  // Containment
  chat("c1", "contain", "hello");
  await result("c1");
  const first = requests[0];
  const text = allText(first);
  for (const decoy of ["DECOY_PI_AGENTS", "DECOY_SKILL", "DECOY_CLAUDE", "DECOY_CWD"]) {
    assert(!text.includes(decoy), `system prompt has none of ${decoy}`);
  }
  assert(text.includes("BIND_SYSTEM"), "system prompt is Bind's");
  assert(!text.includes("coding assistant"), "pi's default preamble is absent");
  assert(JSON.stringify(first.tools.map((t) => t.function.name).sort()) === JSON.stringify(["get_time", "read"]), "declared tools equal Bind's tools exactly");
  assert(text.includes("GOOD_SKILL_DESCRIPTION"), "a valid skill appears in the prompt");
  assert(!text.includes("nodesc"), "a skill with no description does not");
  assert(snapshot(home) === homeBefore, "nothing under the decoy home changed");
  assert(snapshot(parent) === parentBefore, "nothing in the working tree changed");
  assert(first.max_completion_tokens === 4000 || first.max_tokens === 4000, "output cap passes through");

  // A skill command is expanded by the harness.
  const before = requests.length;
  chat("c2", "contain", "/skill:good do it");
  await result("c2");
  assert(allText(requests[before]).includes("Body"), "/skill:name expands the skill body");

  // Follow-up queue
  chat("q1", "queue", "HOLD_OPEN");
  await until((e) => e.method === "chat/delta" && e.params?.token === "q1", "first delta");
  send({ id: "q2", method: "chat/followUp", params: { sessionId: "queue", user: user("released question"), display: { content: "released question" } } });
  assert((await result("q2")).queued === true, "a send during a run is queued");
  assert((await result("q1")).stopReason === "stop", "the run finishes after the queued message");
  const queueFile = lines("queue");
  const roles = queueFile.filter((e) => e.type === "message" && e.message.role !== "system").map((e) => e.message.role);
  assert(roles.join() === "user,assistant,user,assistant", `queued message answered after the first (${roles})`);
  const queuedEntry = queueFile.find((e) => e.type === "message" && JSON.stringify(e.message).includes("released question"));
  assert(queueFile.some((e) => e.customType === "bind.display" && e.data.targetId === queuedEntry.id), "queued message keeps its display record");
  assert(notes("q1", "chat/queue").some((n) => n.followUps === 1), "queue changes are notified");
  send({ id: "q3", method: "chat/followUp", params: { sessionId: "queue", user: user("late") } });
  assert((await result("q3")).queued === false, "a send with no run is refused, not dropped silently");

  // A reply that fails while a message waits doesn't fail what comes after it.
  chat("f1", "failure", "FAIL_HARD");
  await new Promise((r) => setTimeout(r, 300));
  send({ id: "f2", method: "chat/followUp", params: { sessionId: "failure", user: user("second question") } });
  assert((await result("f2")).queued === true, "a message waits behind a reply that will fail");
  assert((await result("f1")).stopReason === "stop", "the run succeeds once the queued message is answered");
  const sentRoles = notes("f1", "chat/entry").filter((n) => n.entry.type === "message" && n.entry.message.role !== "system").map((n) => n.entry.message.stopReason === "error" ? "failed" : n.entry.message.role);
  assert(sentRoles.join() === "user,failed,user,assistant", `the failure reaches the shell in place (${sentRoles})`);

  // A stream dropped mid-chunk is sent again.
  const dropStart = requests.length;
  chat("d1", "dropped", "DROP_ONCE");
  assert((await result("d1")).stopReason === "stop", "a dropped stream recovers");
  assert(requests.length - dropStart === 2, `it is retried once (${requests.length - dropStart})`);
  assert(notes("d1", "chat/retry").some((n) => n.phase === "start"), "the shell is told about the retry");
  chat("d2", "malformed", "MALFORMED_ONCE");
  assert((await result("d2")).stopReason === "stop", "a malformed response is retried");

  // Response limit
  const loopStart = requests.length;
  chat("l1", "loop", "ENDLESS", { maxIterations: 25 });
  const loop = await result("l1");
  assert(requests.length - loopStart === 25, `exactly 25 responses, no 26th (${requests.length - loopStart})`);
  assert(loop.stopReason === "turn_limit", "the stop reason names the limit");
  const sorted = [...toolLatencies].sort((a, b) => a - b);
  console.log(`info response end to tool/execute, median ${sorted[sorted.length >> 1].toFixed(2)} ms over ${sorted.length}`);
  assert(notes("l1", "chat/stopped").some((n) => n.reason === "turn_limit"), "the shell is told why it stopped");

  // Compaction
  for (let i = 0; i < 4; i++) {
    chat(`z${i}`, "compact", `${"long sentence ".repeat(3000)} ${i}`, { model: "small" });
    await result(`z${i}`);
  }
  const compactions = [0, 1, 2, 3].flatMap((i) => notes(`z${i}`, "chat/compaction"));
  assert(compactions.some((n) => n.phase === "start") && compactions.some((n) => n.phase === "end" && !n.error), "a long conversation compacts");
  assert(lines("compact").some((e) => e.type === "compaction"), "the compaction is in the transcript");
  assert(notes("z3", "chat/delta").length > 0, "the conversation continues after compaction");
} catch (err) {
  failures++;
  console.error(`FAIL unexpected: ${err.message}`);
} finally {
  child.stdin.end();
  mock.close();
}
await new Promise((r) => child.on("exit", r));
console.log(failures === 0 ? "\nAll harness tests passed." : `\n${failures} failure(s).`);
process.exit(failures === 0 ? 0 : 1);
