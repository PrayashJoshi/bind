// MUST BE FIRST: stdout is strictly reserved for JSON-RPC 2.0 frames.
import { format } from "node:util";
for (const method of [
  "log",
  "info",
  "warn",
  "debug",
  "trace",
  "dir",
  "table",
  "timeEnd",
] as const) {
  (console as unknown as Record<string, unknown>)[method] = (
    ...args: unknown[]
  ) => {
    process.stderr.write("[console] " + format(...args) + "\n");
  };
}

import { randomUUID } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync, renameSync } from "node:fs";
import { join } from "node:path";
import { homedir } from "node:os";
import type {
  AuthEvent,
  AuthPrompt,
  Message,
  ThinkingLevel,
  UserMessage,
} from "@earendil-works/pi-ai";
import { registerBunOAuthFlows } from "@earendil-works/pi-ai/bun-oauth";
import type { ModelRuntime } from "@earendil-works/pi-coding-agent";
import {
  CancelRequestParams,
  ChatFollowUpParams,
  type ChatFollowUpResult,
  ChatParams,
  type ChatResult,
  CompleteParams,
  type CompleteResult,
  ConfigModelsFileParams,
  type ConfigModelsFileResult,
  ConfigSetBaseUrlParams,
  ConfigSetLocalUrlParams,
  CredentialsDeleteParams,
  CredentialsGetParams,
  CredentialsSetParams,
  CustomProviderDeleteParams,
  CustomProviderSaveParams,
  type CustomProviderSaveResult,
  ModelsRefreshParams,
  type ModelsRefreshResult,
  OAuthLoginParams,
  type OAuthLoginResult,
  PingParams,
  type PingResult,
  PromptsComposeParams,
  type PromptsComposeResult,
  PROTOCOL_VERSION,
  ProvidersListParams,
  type ProvidersListResult,
  type ProviderSummary,
  RpcError,
  WebSearchParams,
} from "./protocol.js";
import { RpcFailure, RpcPeer } from "./rpc.js";
import {
  ConfigStore,
  dataPaths,
  FileCredentialStore,
  migrateLegacyLayout,
} from "./store.js";
import {
  ModelsConfig,
  MODELS_JSON_TEMPLATE,
  ProviderRegistry,
  toPiId,
} from "./providers.js";
import {
  addCustomProvider,
  removeCustomProvider,
  slugifyProviderId,
} from "./custom-providers.js";
import { PromptLibrary } from "./prompts.js";
import { backupKeyOf, withBackupCredential } from "./backup-key.js";
import { failureKind } from "./provider-errors.js";

registerBunOAuthFlows();

const BACKEND_ID = "bind-backend 0.1.0";

function log(message: string): void {
  process.stderr.write(`[bind-backend] ${message}\n`);
}

// --- Directory Resolution ---------------------------------------------------

function resolveDataDir(): string {
  const flag = process.argv.indexOf("--data-dir");
  if (flag !== -1 && process.argv[flag + 1]) return process.argv[flag + 1];
  return join(homedir(), "Library", "Application Support", "Bind", "agent");
}

function resolveChatsDir(): string {
  const flag = process.argv.indexOf("--chats-dir");
  if (flag !== -1 && process.argv[flag + 1]) return process.argv[flag + 1];
  return join(homedir(), "Library", "Application Support", "Bind", "chats");
}

function resolveSkillsDir(): string {
  const flag = process.argv.indexOf("--skills");
  if (flag !== -1 && process.argv[flag + 1]) return process.argv[flag + 1];
  return join(dataDir, "skills");
}

const dataDir = resolveDataDir();
const chatsDir = resolveChatsDir();
const skillsDir = resolveSkillsDir();

mkdirSync(dataDir, { recursive: true, mode: 0o700 });
try {
  chmodSync(dataDir, 0o700);
} catch {}
mkdirSync(chatsDir, { recursive: true });
mkdirSync(skillsDir, { recursive: true });
migrateLegacyLayout(dataDir);

const paths = dataPaths(dataDir);
const credentials = new FileCredentialStore(paths.credentials);
const config = new ConfigStore(paths.settings);
const registry = new ProviderRegistry(credentials, config);
const prompts = PromptLibrary.load();

// pi's session harness costs about 170 ms to evaluate, so it loads after the handshake rather
// than before it. It shares Bind's credentials and takes Bind's providers one at a time, so
// nothing reaches pi's model catalogue or an auth.json.
const harnessDir = join(dataDir, "harness");
mkdirSync(harnessDir, { recursive: true, mode: 0o700 });
let harnessLoad:
  | Promise<{ chat: typeof import("./chat.js"); runtime: ModelRuntime }>
  | undefined;
function loadHarness() {
  harnessLoad ??= (async () => {
    const [chat, { ModelRuntime }] = await Promise.all([
      import("./chat.js"),
      import("@earendil-works/pi-coding-agent"),
    ]);
    const runtime = await ModelRuntime.create({
      credentials,
      modelsPath: null,
      refreshOnCreate: false,
      allowModelNetwork: false,
    });
    return { chat, runtime };
  })();
  return harnessLoad;
}
const harnessProviders = new WeakSet<object>();
function registerWithHarness(runtime: ModelRuntime, providerId: string): void {
  const provider = registry.provider(providerId);
  if (!provider || harnessProviders.has(provider)) return;
  harnessProviders.add(provider);
  runtime.registerNativeProvider(provider);
}

function readModelsText(): string | undefined {
  return existsSync(paths.models) ? readFileSync(paths.models, "utf8") : undefined;
}

function writeModelsText(text: string): void {
  mkdirSync(dataDir, { recursive: true });
  const tmp = `${paths.models}.tmp`;
  writeFileSync(tmp, text);
  renameSync(tmp, paths.models);
}

/** Runs an edit that builds the new models.json text; its failures reach the UI as messages. */
function writeModelsFile(build: () => string): void {
  let text: string;
  try {
    text = build();
  } catch (err) {
    throw new RpcFailure(RpcError.invalidParams, err instanceof Error ? err.message : String(err));
  }
  writeModelsText(text);
}

function reloadModelsConfig(): void {
  registry.applyModelsConfig(ModelsConfig.load(paths.models));
  const error = registry.modelsConfigError;
  if (error) log(error);
}
reloadModelsConfig();

// --- JSON-RPC Peer ----------------------------------------------------------

const peer = new RpcPeer((line) => process.stdout.write(line), log);
const aborts = new Map<string, AbortController>();

const FAILURE_CODES = {
  auth: RpcError.providerAuth,
  limit: RpcError.providerRateLimit,
  unavailable: RpcError.providerUnavailable,
  other: RpcError.internalError,
} as const;

// --- Handlers ---------------------------------------------------------------

async function handleComplete(
  cmd: CompleteParams,
  id: string,
): Promise<CompleteResult> {
  const controller = new AbortController();
  aborts.set(id, controller);
  let collectedText = "";
  try {
    let model = registry.resolveModel(cmd.providerId, cmd.model);
    if (cmd.baseUrl) {
      const trimmed = cmd.baseUrl.trim();
      model = {
        ...model,
        baseUrl: trimmed.endsWith("#")
          ? trimmed.slice(0, -1).trim()
          : trimmed.replace(/\/+$/, ""),
      };
    }
    const messages: Message[] = cmd.messages
      ? (cmd.messages as Message[])
      : cmd.prompt
        ? [{ role: "user", content: cmd.prompt, timestamp: Date.now() }]
        : [{ role: "user", content: "", timestamp: Date.now() }];
    const context = {
      ...(cmd.system ? { systemPrompt: cmd.system } : {}),
      messages,
    };
    const stream = registry.models.streamSimple(model, context, {
      signal: controller.signal,
      maxTokens: cmd.maxTokens,
      ...(cmd.apiKey ? { apiKey: cmd.apiKey } : {}),
    });
    try {
      for await (const event of stream) {
        if (event.type === "text_delta") {
          collectedText += event.delta;
          peer.notify("chat/delta", { token: id, text: event.delta });
        }
      }
      const result = await stream.result();
      if (result.stopReason === "error") {
        throw new RpcFailure(
          FAILURE_CODES[failureKind(result.errorMessage)],
          result.errorMessage ?? "provider error",
        );
      }
      return {
        text: collectedText,
        stopReason: controller.signal.aborted ? "aborted" : result.stopReason,
      };
    } catch (error) {
      if (controller.signal.aborted) {
        return { text: collectedText, stopReason: "aborted" };
      }
      throw error;
    }
  } finally {
    aborts.delete(id);
  }
}

async function handleChat(cmd: ChatParams, id: string): Promise<ChatResult> {
  const controller = new AbortController();
  aborts.set(id, controller);
  try {
    const model = registry.resolveModel(cmd.providerId, cmd.model);
    const { chat, runtime } = await loadHarness();
    registerWithHarness(runtime, cmd.providerId);
    let fallback: ReturnType<typeof registry.resolveModel> | undefined;
    if (cmd.fallback) {
      try {
        fallback = registry.resolveModel(cmd.fallback.providerId, cmd.fallback.model);
        registerWithHarness(runtime, cmd.fallback.providerId);
      } catch (error) {
        // A fallback that's gone must not stop the default model from answering.
        log(`fallback: ${error instanceof Error ? error.message : String(error)}`);
      }
    }
    const stopReason = await chat.runChat(
      { runtime, chatsDir, skillsDir, harnessDir },
      {
        id,
        sessionId: cmd.sessionId,
        model,
        ...(fallback ? { fallback } : {}),
        system: cmd.system ?? prompts.compose([], false).text,
        user: cmd.user as UserMessage,
        ...(cmd.display ? { display: cmd.display } : {}),
        tools: cmd.tools,
        maxTokens: cmd.maxTokens,
        reasoning: cmd.reasoning as ThinkingLevel | undefined,
        maxIterations: cmd.maxIterations,
      },
      controller.signal,
      {
        notify: (method, params) => peer.notify(method, params),
        executeTool: async (name, args, callId, toolSignal) => {
          const effectiveSignal = toolSignal ?? controller.signal;
          const result = await peer.callClient<{
            content: string;
            isError: boolean;
            denied?: boolean;
          }>(
            "tool/execute",
            { token: id, name, args, callId },
            effectiveSignal,
            id,
          );
          return result;
        },
      },
    );
    return { stopReason };
  } finally {
    aborts.delete(id);
    peer.failPending((waiter) => waiter.token === id, new Error("request finished"));
  }
}

async function handleListProviders(): Promise<ProvidersListResult> {
  reloadModelsConfig();
  const providers: ProviderSummary[] = [];
  for (const id of registry.providerIds()) {
    const provider = registry.provider(id);
    if (!provider) continue;
    const piId = toPiId(id);
    let configured = false;
    let source: string | undefined;
    try {
      const check = await registry.models.checkAuth(piId);
      configured = check !== undefined;
      source = check?.source;
    } catch {
      configured = true;
      source = "OAuth (needs re-login)";
    }
    const oauthAvailable = provider.auth.oauth !== undefined;
    const isLocal = registry.isLocal(id);
    const stored = await credentials.read(piId);
    providers.push({
      id,
      name: provider.name,
      models: registry.models.getModels(piId).map((m) => ({
        id: m.id,
        name: m.name,
        reasoning: m.reasoning,
        contextWindow: m.contextWindow,
        maxTokens: m.maxTokens,
        vision: m.input.includes("image"),
      })),
      defaultModel: registry.defaultModelId(id),
      auth: {
        kind: isLocal
          ? "none"
          : oauthAvailable && provider.auth.apiKey === undefined
            ? "oauth"
            : "api-key",
        oauthAvailable,
        oauthLabel: provider.auth.oauth?.loginLabel,
        signedIn: stored?.type === "oauth",
        configured: isLocal ? true : configured,
        source,
        hasStoredKey: stored?.type === "api_key" && !!stored.key,
        hasBackupKey: backupKeyOf(stored) !== undefined,
      },
      isLocal,
      custom: registry.isCustom(id),
      baseUrlOverride: config.get().baseUrlOverrides[id],
      localUrl: isLocal
        ? (config.get().localProviders[id] ?? provider.baseUrl)
        : undefined,
    });
  }
  return { providers, modelsConfigError: registry.modelsConfigError };
}

// --- Web search ----------------------------------------------------------------

const CODEX = "openai-codex";
let webSearchLoad: Promise<import("./websearch.js").WebSearch> | undefined;

/** Loaded on the first search, so start-up doesn't pay for it. */
function loadWebSearch() {
  webSearchLoad ??= import("./websearch.js").then(
    (m) =>
      new m.WebSearch({
        model: () => registry.defaultModelId(CODEX),
        auth: async () => {
          const resolved = await registry.models.getAuth(toPiId(CODEX)).catch(() => undefined);
          const token = resolved?.auth.apiKey;
          if (!token) return undefined;
          const stored = (await credentials.read(toPiId(CODEX))) as { accountId?: unknown } | undefined;
          const accountId = typeof stored?.accountId === "string" && stored.accountId ? stored.accountId : m.accountIdFromToken(token);
          return accountId ? { token, accountId } : undefined;
        },
      }),
  );
  return webSearchLoad;
}

async function handleWebSearch(params: WebSearchParams, id: string): Promise<Record<string, never>> {
  const controller = new AbortController();
  aborts.set(id, controller);
  const started = performance.now();
  try {
    const [search, { WebSearchUnavailable }] = await Promise.all([loadWebSearch(), import("./websearch.js")]);
    try {
      const result = await search.run(params.queries, params.contextSize, controller.signal, (progress) =>
        peer.notify("web/progress", { token: id, ...progress, elapsedMs: Math.round(performance.now() - started) }),
      );
      // Sent before the response, so the shell has it when the call returns.
      peer.notify("web/result", { token: id, ...result, elapsedMs: Math.round(performance.now() - started) });
      return {};
    } catch (error) {
      if (error instanceof WebSearchUnavailable) throw new RpcFailure(RpcError.notConfigured, error.message);
      throw error;
    }
  } finally {
    aborts.delete(id);
  }
}

/** OpenAI's sign-in identifies an installation by a stable UUID. Kept with Bind's own data. */
function installationId(): string {
  const path = join(dataDir, "installation-id");
  try {
    const existing = readFileSync(path, "utf8").trim();
    if (existing) return existing;
  } catch {
    // First sign-in on this machine.
  }
  const id = randomUUID();
  writeFileSync(path, id, { mode: 0o600 });
  return id;
}

async function handleOAuthLogin(
  cmd: OAuthLoginParams,
  id: string,
): Promise<OAuthLoginResult> {
  const controller = new AbortController();
  aborts.set(id, controller);
  try {
    await registry.models.login(toPiId(cmd.providerId), "oauth", {
      signal: controller.signal,
      notify: (event: AuthEvent) => {
        if (event.type === "info" || event.type === "progress") {
          peer.notify("oauth/notify", {
            token: id,
            kind: event.type,
            message: event.message,
          });
        } else if (event.type === "auth_url") {
          peer.notify("oauth/notify", {
            token: id,
            kind: "auth_url",
            url: event.url,
          });
        } else {
          peer.notify("oauth/notify", {
            token: id,
            kind: "device_code",
            userCode: event.userCode,
            verificationUri: event.verificationUri,
          });
        }
      },
      prompt: async (prompt: AuthPrompt) => {
        const answer = await peer.callClient<{ value?: string }>(
          "oauth/prompt",
          {
            token: id,
            promptType: prompt.type,
            message: prompt.message,
            ...("placeholder" in prompt && prompt.placeholder
              ? { placeholder: prompt.placeholder }
              : {}),
            ...(prompt.type === "select"
              ? {
                  options: prompt.options.map((o) => ({
                    id: o.id,
                    label: o.label,
                  })),
                }
              : {}),
          },
          prompt.signal,
          id,
        );
        if (answer.value === undefined) throw new Error("cancelled");
        return answer.value;
      },
    }, { getDeviceId: installationId, agentName: "Bind" });
    return {};
  } finally {
    aborts.delete(id);
  }
}

// --- Method Registration ----------------------------------------------------

function registerMethods(): void {
  peer.onRequest("ping", PingParams, (): PingResult => ({
    protocol: PROTOCOL_VERSION,
    backend: BACKEND_ID,
  }));

  peer.onRequest("providers/list", ProvidersListParams, () =>
    handleListProviders(),
  );

  peer.onRequest(
    "providers/custom/save",
    CustomProviderSaveParams,
    async (p): Promise<CustomProviderSaveResult> => {
      if (p.backupApiKey !== undefined && (p.apiKey === undefined || p.apiKey === p.backupApiKey)) {
        throw new RpcFailure(RpcError.invalidParams, "A backup key needs a different main API key");
      }
      const id = slugifyProviderId(p.name);
      if (!id) {
        throw new RpcFailure(RpcError.invalidParams, "Give the provider a name with letters or numbers");
      }
      if (registry.provider(id) && !registry.isCustom(id)) {
        throw new RpcFailure(RpcError.invalidParams, `"${id}" is a built-in provider`);
      }
      // The file decides collisions, not the registry: a broken entry is
      // missing from the registry but still in the file.
      writeModelsFile(() =>
        addCustomProvider(readModelsText(), id, {
          name: p.name,
          baseUrl: p.baseUrl,
          models: p.models,
        }),
      );
      if (p.apiKey !== undefined) {
        const credential = { type: "api_key" as const, key: p.apiKey };
        await credentials.modify(toPiId(id), async () =>
          withBackupCredential(credential, p.backupApiKey),
        );
      }
      reloadModelsConfig();
      return { id };
    },
  );

  peer.onRequest("providers/custom/delete", CustomProviderDeleteParams, async (p) => {
    if (!registry.isCustom(p.id)) {
      throw new RpcFailure(RpcError.invalidParams, `"${p.id}" is not a custom provider`);
    }
    writeModelsFile(() => removeCustomProvider(readModelsText(), p.id));
    await credentials.delete(toPiId(p.id));
    reloadModelsConfig();
    return {};
  });

  peer.onRequest("credentials/set", CredentialsSetParams, async (p) => {
    const key = p.apiKey ?? p.key;
    if (!key) {
      throw new RpcFailure(RpcError.invalidParams, "apiKey or key is required");
    }
    const piId = toPiId(p.providerId);
    if (p.slot === "backup") {
      const current = await credentials.read(piId);
      if (current?.type !== "api_key" || !current.key) {
        throw new RpcFailure(RpcError.invalidParams, "Save the main API key before adding a backup");
      }
      if (current.key === key) {
        throw new RpcFailure(RpcError.invalidParams, "The backup key is the same as the main key");
      }
      await credentials.modify(piId, async (c) =>
        c?.type === "api_key" ? withBackupCredential(c, key) : undefined,
      );
    } else {
      // A new main key keeps the backup that was saved beside the old one.
      await credentials.modify(piId, async (c) =>
        withBackupCredential({ type: "api_key", key }, backupKeyOf(c)),
      );
    }
    return {};
  });

  peer.onRequest("credentials/get", CredentialsGetParams, async (p) => {
    const auth = await registry.models.getAuth(toPiId(p.providerId));
    if (auth?.auth.apiKey !== undefined) return { apiKey: auth.auth.apiKey };
    const stored = await credentials.read(toPiId(p.providerId));
    return { apiKey: stored?.type === "api_key" ? stored.key : null };
  });

  peer.onRequest("credentials/delete", CredentialsDeleteParams, async (p) => {
    const piId = toPiId(p.providerId);
    if (p.slot === "backup") {
      await credentials.modify(piId, async (c) =>
        c?.type === "api_key" ? withBackupCredential(c, undefined) : undefined,
      );
    } else {
      await credentials.delete(piId);
    }
    return {};
  });

  peer.onRequest("config/setBaseUrl", ConfigSetBaseUrlParams, (p) => {
    config.update((c) => {
      if (p.baseUrl && p.baseUrl.trim() !== "") {
        c.baseUrlOverrides[p.providerId] = p.baseUrl.trim();
      } else {
        delete c.baseUrlOverrides[p.providerId];
      }
    });
    return {};
  });

  peer.onRequest("config/setLocalUrl", ConfigSetLocalUrlParams, (p) => {
    let url = p.baseUrl.trim().replace(/\/+$/, "");
    if (p.providerId === "ollama" && !url.endsWith("/v1")) {
      url = `${url}/v1`;
    }
    config.update((c) => {
      c.localProviders[p.providerId] = url;
    });
    registry.registerLocalProviders();
    return {};
  });

  peer.onRequest(
    "config/modelsFile",
    ConfigModelsFileParams,
    (p): ConfigModelsFileResult => {
      if (p.create && !existsSync(paths.models)) {
        mkdirSync(dataDir, { recursive: true });
        writeFileSync(paths.models, MODELS_JSON_TEMPLATE);
      }
      reloadModelsConfig();
      return {
        path: paths.models,
        exists: existsSync(paths.models),
        error: registry.modelsConfigError,
      };
    },
  );

  peer.onRequest(
    "models/refresh",
    ModelsRefreshParams,
    async (p): Promise<ModelsRefreshResult> => {
      const piId = p.providerId ? toPiId(p.providerId) : undefined;
      const result = await registry.models.refresh(
        piId ? { providers: [piId] } : undefined,
      );
      const errors = [...result.errors.entries()].map(
        ([prov, e]) => `${prov}: ${e instanceof Error ? e.message : String(e)}`,
      );
      if (errors.length > 0) {
        throw new RpcFailure(RpcError.providerUnavailable, errors.join("; "));
      }
      const rawModels = piId
        ? registry.models.getModels(piId)
        : registry
            .providerIds()
            .flatMap((id) => registry.models.getModels(toPiId(id)));
      const models = rawModels.map((m) => ({
        id: m.id,
        name: m.name,
        reasoning: m.reasoning,
        contextWindow: m.contextWindow,
        maxTokens: m.maxTokens,
        vision: m.input.includes("image"),
      }));
      return { models };
    },
  );

  peer.onRequest(
    "prompts/compose",
    PromptsComposeParams,
    (p): PromptsComposeResult => {
      const { text } = prompts.compose(p.mixins, p.hasReadTool);
      return { prompt: text };
    },
  );

  peer.onRequest("complete", CompleteParams, (params, id) =>
    handleComplete(params, id),
  );

  // Register both chat/send and chat (for compatibility)
  peer.onRequest("chat/send", ChatParams, (params, id) =>
    handleChat(params, id),
  );
  peer.onRequest("chat", ChatParams, (params, id) => handleChat(params, id));

  peer.onRequest(
    "chat/followUp",
    ChatFollowUpParams,
    async (p): Promise<ChatFollowUpResult> => ({
      queued: await (await loadHarness()).chat.queueFollowUp(
        p.sessionId,
        p.user as UserMessage,
        p.display,
      ),
    }),
  );

  peer.onRequest("web/search", WebSearchParams, (params, id) => handleWebSearch(params, id));

  peer.onRequest("oauth/login", OAuthLoginParams, (params, id) =>
    handleOAuthLogin(params, id),
  );

  peer.onNotification("$/cancelRequest", CancelRequestParams, ({ id }) => {
    aborts.get(id)?.abort();
  });
}

// --- Framing & Lifecyle -----------------------------------------------------

function handleLine(line: string): void {
  const trimmed = line.endsWith("\r") ? line.slice(0, -1) : line;
  if (trimmed === "") return;
  void peer.handleLine(trimmed);
}

let buffer: Buffer = Buffer.alloc(0);
process.stdin.on("data", (chunk: Buffer) => {
  buffer = buffer.length === 0 ? chunk : Buffer.concat([buffer, chunk]);
  let newline: number;
  while ((newline = buffer.indexOf(0x0a)) !== -1) {
    const line = buffer.subarray(0, newline).toString("utf8");
    buffer = buffer.subarray(newline + 1);
    handleLine(line);
  }
});

process.stdin.on("end", () => {
  for (const controller of aborts.values()) controller.abort();
  peer.failPending(() => true, new Error("backend process terminating"));
  process.exit(0);
});

registerMethods();

void registry.models.refresh({ allowNetwork: true }).catch(() => {});
// Warm the harness once the handshake is done, so a first message doesn't pay for it.
setTimeout(() => void loadHarness().catch((e) => log(`harness: ${e}`)), 1000);
log(`started (${BACKEND_ID}, protocol ${PROTOCOL_VERSION}, data ${dataDir})`);
