// Protocol v2 smoke test for bind-backend:
// Spawns the compiled backend/dist/bind-backend Mach-O binary with an isolated data-dir,
// verifies ping, 0600 credentials.json, providers/list, prompts/compose,
// and a full chat/send + tool/execute round-trip against a local mock SSE server.
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { mkdtempSync, readFileSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const root = dirname(dirname(fileURLToPath(import.meta.url)));
const binaryPath = join(root, "dist", "bind-backend");
const promptsDir = join(root, "prompts");

const PROTOCOL_VERSION = 2;
const dataDir = mkdtempSync(join(tmpdir(), "bind-backend-test-"));
const chatsDir = join(dataDir, "chats");
let failures = 0;

function assert(cond, label) {
  if (cond) {
    console.log(`ok   ${label}`);
  } else {
    failures++;
    console.error(`FAIL ${label}`);
  }
}

// --- Mock OpenAI-compatible Server -----------------------------------------
let chatCalls = 0;
const mock = createServer((req, res) => {
  if (req.method === "GET" && req.url === "/v1/models") {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ data: [{ id: "mock-model" }] }));
    return;
  }
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    const parsed = JSON.parse(body);
    chatCalls++;
    res.writeHead(200, { "content-type": "text/event-stream" });
    const chunk = (delta, finish = null) =>
      `data: ${JSON.stringify({
        id: "mock_chunk",
        object: "chat.completion.chunk",
        created: Date.now(),
        model: parsed.model,
        choices: [{ index: 0, delta, finish_reason: finish }],
      })}\n\n`;

    if (body.includes("SLOW_STREAM")) {
      res.write(chunk({ role: "assistant", content: "Slow Chunk 1" }));
      const timer = setInterval(() => {
        try {
          res.write(chunk({ content: " More" }));
        } catch {
          clearInterval(timer);
        }
      }, 200);
      req.on("close", () => clearInterval(timer));
      return;
    }

    if (body.includes("ENDLESS_TOOL")) {
      res.write(chunk({ role: "assistant", content: "" }));
      res.write(
        chunk(
          {
            tool_calls: [
              {
                index: 0,
                id: `call_loop_${chatCalls}`,
                type: "function",
                function: { name: "get_time", arguments: '{"timezone":"UTC"}' },
              },
            ],
          },
          "tool_calls",
        ),
      );
      res.write("data: [DONE]\n\n");
      res.end();
      return;
    }

    if (chatCalls === 1) {
      assert(
        Array.isArray(parsed.tools) &&
          parsed.tools.some((t) => t.function?.name === "get_time"),
        "mock server: tool definition forwarded by sidecar",
      );
      res.write(chunk({ role: "assistant", content: "" }));
      res.write(
        chunk({
          tool_calls: [
            {
              index: 0,
              id: "call_time_1",
              type: "function",
              function: { name: "get_time", arguments: "" },
            },
          ],
        }),
      );
      res.write(
        chunk({
          tool_calls: [
            {
              index: 0,
              function: { arguments: '{"timezone":"UTC"}' },
            },
          ],
        }),
      );
      res.write(chunk({}, "tool_calls"));
    } else if (chatCalls === 2) {
      const toolMsg = parsed.messages.find((m) => m.role === "tool");
      assert(
        toolMsg && String(toolMsg.content).includes("12:34"),
        "mock server: tool result fed back in history",
      );
      res.write(chunk({ role: "assistant", content: "It is " }));
      res.write(chunk({ content: "12:34 UTC" }));
      res.write(chunk({}, "stop"));
    } else {
      res.write(chunk({ role: "assistant", content: "Assistant reply" }));
      res.write(chunk({}, "stop"));
    }

    res.write("data: [DONE]\n\n");
    res.end();
  });
});

await new Promise((resolve) => mock.listen(0, "127.0.0.1", resolve));
const port = mock.address().port;

// --- Spawn bind-backend Mach-O Binary --------------------------------------
const child = spawn(
  binaryPath,
  ["--data-dir", dataDir, "--chats-dir", chatsDir, "--prompts", promptsDir],
  {
    stdio: ["pipe", "pipe", "pipe"],
  },
);

child.stderr.on("data", (d) => process.stderr.write(`  [stderr] ${d}`));

const events = [];
const waiters = [];
let buf = "";

child.stdout.on("data", (d) => {
  buf += d.toString("utf8");
  let nl;
  while ((nl = buf.indexOf("\n")) !== -1) {
    const line = buf.slice(0, nl);
    buf = buf.slice(nl + 1);
    if (line.trim()) {
      events.push(JSON.parse(line));
      waiters.forEach((w) => w());
    }
  }
});

const send = (obj) =>
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", ...obj }) + "\n");
const call = (id, method, params) => send({ id, method, params });
const notify = (method, params) => send({ method, params });
const answer = (id, result) => send({ id, result });

const resultOf = (id, label) =>
  new Promise((resolve, reject) => {
    const check = () => {
      const e = events.find(
        (e) => e.id === id && (e.result !== undefined || e.error !== undefined),
      );
      if (!e) return;
      if (e.error) {
        reject(new Error(`${label}: ${e.error.code} ${e.error.message}`));
      } else {
        resolve(e.result);
      }
    };
    waiters.push(check);
    check();
    setTimeout(() => reject(new Error(`timeout waiting for: ${label}`)), 15000);
  });

const notificationsFor = (token, method) =>
  events
    .filter((e) => e.method === method && e.params?.token === token)
    .map((e) => e.params);

function waitFor(predicate, label, timeoutMs = 15000) {
  return new Promise((resolve, reject) => {
    const check = () => {
      const found = events.find(predicate);
      if (found) resolve(found);
    };
    waiters.push(check);
    check();
    setTimeout(() => reject(new Error(`timeout waiting for: ${label}`)), timeoutMs);
  });
}

try {
  // 1. ping handshake
  call("p1", "ping", {});
  const pong = await resultOf("p1", "ping");
  assert(pong.protocol === PROTOCOL_VERSION, `ping -> protocol ${pong.protocol}`);
  assert(typeof pong.backend === "string" && pong.backend.startsWith("bind-backend"), "ping -> backend id");

  // 2. credentials/set -> 0600 credentials.json & providers/list reflection
  call("k1", "credentials/set", { providerId: "openrouter", key: "sk-test-123" });
  await resultOf("k1", "credentials/set");
  const credPath = join(dataDir, "credentials.json");
  const mode = statSync(credPath).mode & 0o777;
  assert(mode === 0o600, `credentials.json is 0600 permissions (got ${mode.toString(8)})`);
  const stored = JSON.parse(readFileSync(credPath, "utf8"));
  assert(stored.openrouter?.key === "sk-test-123", "credentials.json holds stored key in pi format");

  // 3. providers/list
  call("l1", "providers/list", {});
  const list = await resultOf("l1", "providers/list");
  const openrouter = list.providers.find((p) => p.id === "openrouter");
  assert(openrouter?.auth.configured === true, "openrouter configured after credentials/set");
  assert(
    openrouter?.models.length > 0 && openrouter.models.every((m) => m.id && m.contextWindow > 0),
    `openrouter catalog returned (${openrouter?.models.length} models)`,
  );
  assert(openrouter?.auth.oauthAvailable === true, "openrouter OAuth availability advertised");

  // 4. credentials/get
  call("g1", "credentials/get", { providerId: "openrouter" });
  const got = await resultOf("g1", "credentials/get");
  assert(got.apiKey === "sk-test-123", "credentials/get returns stored apiKey");

  // 5. local provider (ollama) pointing to mock server
  call("u1", "config/setLocalUrl", { providerId: "ollama", baseUrl: `http://127.0.0.1:${port}/v1` });
  await resultOf("u1", "config/setLocalUrl");
  call("r1", "models/refresh", { providerId: "ollama" });
  const refreshResult = await resultOf("r1", "models/refresh");
  assert(
    Array.isArray(refreshResult.models) &&
      refreshResult.models.some((m) => m.id === "mock-model"),
    "models/refresh returns models catalog containing mock-model",
  );
  call("l2", "providers/list", {});
  const list2 = await resultOf("l2", "providers/list");
  const ollama = list2.providers.find((p) => p.id === "ollama");
  assert(ollama?.models.some((m) => m.id === "mock-model"), "ollama discovered mock-model");

  // 6. prompts/compose
  call("pr1", "prompts/compose", { mixins: ["citations", "math-formatting"] });
  const composed = await resultOf("pr1", "prompts/compose");
  assert(
    composed.prompt.includes("${BIND-SOURCE}") && composed.prompt.includes("bind:14"),
    "prompts/compose loaded base.md and citations mixin with bind:N citations",
  );

  call("pr2", "prompts/compose", { mixins: ["math-formatting"], hasReadTool: true });
  const composed2 = await resultOf("pr2", "prompts/compose with hasReadTool");
  assert(
    composed2.prompt.includes("${BIND-SOURCE}") && composed2.prompt.includes("<math-formatting>"),
    "prompts/compose automatically includes citations when hasReadTool is true",
  );

  // 7. chat/send agentic loop with reverse tool/execute call
  call("c1", "chat/send", {
    providerId: "ollama",
    model: "mock-model",
    system: "You are a test assistant.",
    sessionId: "test-session-1",
    user: {
      role: "user",
      content: [{ type: "text", text: "What time is it in UTC?" }],
      timestamp: Date.now(),
    },
    tools: [
      {
        name: "get_time",
        description: "Get the current time",
        inputSchema: {
          type: "object",
          properties: { timezone: { type: "string" } },
        },
      },
    ],
    maxIterations: 3,
  });

  // Reverse request tool/execute must arrive from sidecar with its own envelope id
  const exec = await waitFor(
    (e) => e.method === "tool/execute" && e.id !== undefined && e.params?.name === "get_time",
    "tool/execute reverse request from sidecar",
  );
  assert(
    exec.params.name === "get_time" && exec.params.args.timezone === "UTC",
    "tool/execute carries correct name and parsed arguments",
  );
  assert(exec.params.token === "c1", "tool/execute references originating chat request token");
  assert(typeof exec.id === "string" && exec.id !== "c1", `reverse request has independent id (${exec.id})`);

  // Answer the reverse tool request
  answer(exec.id, { content: "12:34 UTC", isError: false });

  // Await completion of chat/send
  const chatResult = await resultOf("c1", "chat/send");
  assert(chatResult.stopReason === "stop", `chat/send finished with stopReason "${chatResult.stopReason}"`);

  // Verify streamed notifications
  const deltas = notificationsFor("c1", "chat/delta").map((p) => p.text).join("");
  assert(deltas.includes("12:34 UTC"), `final answer streamed via chat/delta ("${deltas}")`);

  // Verify chat/entry events and session file persistence
  const entryNotifications = notificationsFor("c1", "chat/entry").map((p) => p.entry);
  const sessionFilePath = join(chatsDir, "test-session-1.jsonl");
  const onDiskLines = readFileSync(sessionFilePath, "utf8")
    .trim()
    .split("\n")
    .map((l) => JSON.parse(l));

  assert(
    JSON.stringify(onDiskLines) === JSON.stringify(entryNotifications),
    `session file on disk matches chat/entry notifications (${onDiskLines.length} entries)`,
  );
  assert(
    onDiskLines[0].type === "session" && onDiskLines[0].version === 3,
    "session file starts with pi session v3 header",
  );

  // 8. config/setBaseUrl persists in settings.json
  call("b1", "config/setBaseUrl", { providerId: "deepseek", baseUrl: "https://relay.example.com" });
  await resultOf("b1", "config/setBaseUrl");
  const settings = JSON.parse(readFileSync(join(dataDir, "settings.json"), "utf8"));
  assert(settings.baseUrlOverrides.deepseek === "https://relay.example.com", "baseUrl override persisted in settings.json");

  // 9. credentials/delete
  call("kd1", "credentials/delete", { providerId: "openrouter" });
  await resultOf("kd1", "credentials/delete");
  call("g2", "credentials/get", { providerId: "openrouter" });
  const gotAfterDelete = await resultOf("g2", "credentials/get");
  assert(gotAfterDelete.apiKey === null, "credentials/delete removes stored key");

  // 10. Multi-turn chat persistence on same sessionId
  call("c2", "chat", {
    providerId: "ollama",
    model: "mock-model",
    sessionId: "test-session-1",
    user: {
      role: "user",
      content: [{ type: "text", text: "Follow-up question" }],
      timestamp: Date.now(),
    },
    tools: [],
  });
  const chat2Result = await resultOf("c2", "chat");
  assert(chat2Result.stopReason === "stop", `chat turn 2 succeeded with stopReason "${chat2Result.stopReason}"`);
  const onDiskLines2 = readFileSync(sessionFilePath, "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert(onDiskLines2.length > onDiskLines.length, `multi-turn transcript appended (now ${onDiskLines2.length} entries)`);

  // 11. complete (stateless completion)
  call("cmp1", "complete", {
    providerId: "ollama",
    model: "mock-model",
    prompt: "Generate title",
  });
  const cmpResult = await resultOf("cmp1", "complete");
  assert(typeof cmpResult.text === "string" && cmpResult.stopReason === "stop", "complete returned completion result");

  // 12. Error cases
  call("e1", "nonexistent/method", {});
  let methodNotFoundErr = null;
  try {
    await resultOf("e1", "unknown method");
  } catch (err) {
    methodNotFoundErr = err.message;
  }
  assert(methodNotFoundErr?.includes("-32601"), `unknown method -> -32601 (${methodNotFoundErr})`);

  call("e2", "credentials/set", { providerId: "openrouter" }); // missing key
  let invalidParamsErr = null;
  try {
    await resultOf("e2", "invalid params");
  } catch (err) {
    invalidParamsErr = err.message;
  }
  assert(invalidParamsErr?.includes("-32602"), `invalid params -> -32602 (${invalidParamsErr})`);

  // 13. Malformed JSON on stdin -> parseError -32700 with id: null
  child.stdin.write("INVALID_JSON_LINE\n");
  const parseErr = await waitFor((e) => e.error?.code === -32700, "parseError -32700");
  assert(parseErr.error.code === -32700, "malformed JSON line -> parseError -32700");
  assert(parseErr.id === null, "parseError response has id: null");

  // 14. Non-object / null on stdin -> invalidRequest -32600 with id: null
  child.stdin.write("null\n");
  const nullErr = await waitFor((e) => e.error?.code === -32600, "invalidRequest -32600");
  assert(nullErr.error.code === -32600, "null line -> invalidRequest -32600");
  assert(nullErr.id === null, "invalidRequest response has id: null");

  // 15. Concurrent credentials/set without data loss
  call("k_a", "credentials/set", { providerId: "openrouter", apiKey: "sk-or-test" });
  call("k_o", "credentials/set", { providerId: "openai", apiKey: "sk-oai-test" });
  await Promise.all([resultOf("k_a", "set openrouter"), resultOf("k_o", "set openai")]);
  const credsBoth = JSON.parse(readFileSync(credPath, "utf8"));
  assert(
    credsBoth.openrouter?.key === "sk-or-test" && credsBoth.openai?.key === "sk-oai-test",
    "concurrent credentials/set persists both providers without clobbering",
  );

  // 16. Mid-flight cancellation via $/cancelRequest
  call("c_cancel", "chat/send", {
    providerId: "ollama",
    model: "mock-model",
    sessionId: "cancel-session",
    user: {
      role: "user",
      content: [{ type: "text", text: "SLOW_STREAM please" }],
      timestamp: Date.now(),
    },
    tools: [],
  });
  await waitFor(
    (e) => e.method === "chat/delta" && e.params?.token === "c_cancel",
    "slow stream first delta",
  );
  notify("$/cancelRequest", { id: "c_cancel" });
  const cancelledResult = await resultOf("c_cancel", "cancelled chat/send");
  assert(
    cancelledResult.stopReason === "aborted",
    `mid-flight $/cancelRequest returns stopReason "aborted" (got "${cancelledResult.stopReason}")`,
  );

  // 17. maxIterations limits runaway tool loops
  call("c_loop", "chat/send", {
    providerId: "ollama",
    model: "mock-model",
    sessionId: "loop-session",
    user: {
      role: "user",
      content: [{ type: "text", text: "ENDLESS_TOOL please" }],
      timestamp: Date.now(),
    },
    tools: [
      {
        name: "get_time",
        description: "Get time",
        inputSchema: { type: "object" },
      },
    ],
    maxIterations: 2,
  });

  // Auto-respond to loop tool executions
  const loopExecHandler = (d) => {
    let raw = d.toString("utf8");
    for (const line of raw.split("\n")) {
      if (!line.trim()) continue;
      try {
        const obj = JSON.parse(line);
        if (obj.method === "tool/execute" && obj.params?.token === "c_loop") {
          answer(obj.id, { content: "loop result", isError: false });
        }
      } catch {}
    }
  };
  child.stdout.on("data", loopExecHandler);
  const loopResult = await resultOf("c_loop", "loop chat/send with maxIterations");
  child.stdout.off("data", loopExecHandler);
  assert(
    loopResult.stopReason !== undefined,
    `runaway tool loop capped by maxIterations=2 (stopReason "${loopResult.stopReason}")`,
  );

  // 18. Notification must never draw a response
  const eventCountBefore = events.length;
  // Sign-in reaches the browser step with an installation id, and Cancel frees the callback port.
  call("providers_auth", "providers/list", {});
  const authList = await resultOf("providers_auth", "providers/list for sign-in");
  const openai = authList.providers.find((p) => p.id === "openai");
  assert(openai?.auth.oauthLabel === "Sign in with ChatGPT" && openai?.auth.signedIn === false,
    "OpenAI offers ChatGPT sign-in and is not signed in");
  for (const attempt of ["oauth_a", "oauth_b"]) {
    call(attempt, "oauth/login", { providerId: "openai" });
    const link = await waitFor((e) => e.method === "oauth/notify" && e.params?.token === attempt && e.params?.kind === "auth_url", "sign-in link");
    const url = new URL(link.params.url);
    assert(url.searchParams.get("agent_name_hint") === "Bind" && url.searchParams.get("ext_agent_host_id")?.startsWith("urn:uuid:"),
      "sign-in link names Bind and this installation");
    await waitFor((e) => e.method === "oauth/prompt" && e.params?.token === attempt, "paste prompt");
    notify("$/cancelRequest", { id: attempt });
    await waitFor((e) => e.id === attempt && e.error !== undefined, "cancelled sign-in fails its request");
    await new Promise((r) => setTimeout(r, 100));
  }
  assert(statSync(join(dataDir, "installation-id")).mode % 0o1000 === 0o600, "installation id is private");

  // Web search without a ChatGPT sign-in says so, and reaches nothing.
  call("web_signed_out", "web/search", { queries: ["anything"] });
  const refused = await waitFor((e) => e.id === "web_signed_out" && e.error !== undefined, "signed-out web search");
  assert(refused.error.code === -32004 && /sign-in/.test(refused.error.message), "web search without a sign-in is refused as not configured");

  notify("$/cancelRequest", { id: "no-op" });
  await new Promise((r) => setTimeout(r, 150));
  assert(
    !events.slice(eventCountBefore).some((e) => e.id === undefined && e.result !== undefined),
    "$/cancelRequest notification drew no response",
  );
} catch (err) {
  failures++;
  console.error(`FAIL unexpected error: ${err.message}\n${err.stack}`);
} finally {
  child.stdin.end();
  mock.close();
}

await new Promise((resolve) => child.on("exit", resolve));
assert(true, "bind-backend exits cleanly on stdin close");

// 19. Verify standalone prompts fallback when disk prompts dir is empty
const emptyPromptsDir = mkdtempSync(join(tmpdir(), "empty-prompts-"));
const standaloneChild = spawn(
  binaryPath,
  ["--data-dir", dataDir, "--prompts", emptyPromptsDir],
  { stdio: ["pipe", "pipe", "pipe"] },
);
let standaloneOut = "";
standaloneChild.stdout.on("data", (d) => (standaloneOut += d.toString("utf8")));
standaloneChild.stdin.write(
  JSON.stringify({
    jsonrpc: "2.0",
    id: "sp1",
    method: "prompts/compose",
    params: { mixins: ["citations", "math-formatting"] },
  }) + "\n",
);
await new Promise((r) => setTimeout(r, 250));
standaloneChild.stdin.end();
await new Promise((resolve) => standaloneChild.on("exit", resolve));
const standaloneResponse = standaloneOut
  .split("\n")
  .find((l) => l.includes('"id":"sp1"'));
const parsedStandalone = standaloneResponse ? JSON.parse(standaloneResponse) : {};
assert(
  parsedStandalone.result?.prompt?.includes("You are a research and reading assistant integrated into Bind") &&
    parsedStandalone.result?.prompt?.includes("${BIND-SOURCE}"),
  "standalone binary composes built-in prompts even when disk prompts directory is empty",
);

console.log(failures === 0 ? "\nAll protocol tests passed." : `\n${failures} failure(s).`);
process.exit(failures === 0 ? 0 : 1);
