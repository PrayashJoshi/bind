import {
  createModels,
  createProvider,
  type Api,
  type Model,
  type Models,
  type MutableModels,
  type Provider,
  type ProviderStreams,
} from "@earendil-works/pi-ai";
import { anthropicProvider } from "@earendil-works/pi-ai/providers/anthropic";
import { openaiProvider } from "@earendil-works/pi-ai/providers/openai";
import { googleProvider } from "@earendil-works/pi-ai/providers/google";
import { deepseekProvider } from "@earendil-works/pi-ai/providers/deepseek";
import { groqProvider } from "@earendil-works/pi-ai/providers/groq";
import { xaiProvider } from "@earendil-works/pi-ai/providers/xai";
import { openrouterProvider } from "@earendil-works/pi-ai/providers/openrouter";
import { nvidiaProvider } from "@earendil-works/pi-ai/providers/nvidia";
import { mistralProvider } from "@earendil-works/pi-ai/providers/mistral";
import { moonshotaiProvider } from "@earendil-works/pi-ai/providers/moonshotai";
import { fireworksProvider } from "@earendil-works/pi-ai/providers/fireworks";
import { cerebrasProvider } from "@earendil-works/pi-ai/providers/cerebras";
import { huggingfaceProvider } from "@earendil-works/pi-ai/providers/huggingface";
import { togetherProvider } from "@earendil-works/pi-ai/providers/together";
import { minimaxProvider } from "@earendil-works/pi-ai/providers/minimax";
import { zaiProvider } from "@earendil-works/pi-ai/providers/zai";
import { xiaomiProvider } from "@earendil-works/pi-ai/providers/xiaomi";
import { openaiCodexProvider } from "@earendil-works/pi-ai/providers/openai-codex";
import { githubCopilotProvider } from "@earendil-works/pi-ai/providers/github-copilot";
import { openAICompletionsApi } from "@earendil-works/pi-ai/api/openai-completions.lazy";
import { openAIResponsesApi } from "@earendil-works/pi-ai/api/openai-responses.lazy";
import { anthropicMessagesApi } from "@earendil-works/pi-ai/api/anthropic-messages.lazy";
import { googleGenerativeAIApi } from "@earendil-works/pi-ai/api/google-generative-ai.lazy";
import type { ConfigStore, FileCredentialStore } from "./store.js";
import { backupKeyOf, withBackupKey } from "./backup-key.js";
import { readFileSync } from "node:fs";
import { z } from "zod";

const BIND_TO_PI: Record<string, string> = {
  kimi: "moonshotai",
};
const PI_TO_BIND: Record<string, string> = Object.fromEntries(
  Object.entries(BIND_TO_PI).map(([bind, pi]) => [pi, bind]),
);

export const toPiId = (id: string): string => BIND_TO_PI[id] ?? id;
export const toBindId = (id: string): string => PI_TO_BIND[id] ?? id;

const PROVIDER_ORDER = [
  // "anthropic",
  "openai",
  "google",
  "openrouter",
  "nvidia",
  "openai-codex",
  // "github-copilot",
  "ollama",
  // "lmstudio",
  // "deepseek",
  // "groq",
  // "xai",
  // "mistral",
  // "kimi",
  // "fireworks",
  // "cerebras",
  // "huggingface",
  // "together",
  // "minimax",
  // "zai",
  // "xiaomi",
];

const DEFAULT_MODELS: Record<string, string> = {
  // anthropic: "claude-sonnet-4-5",
  openai: "gpt-4o",
  google: "gemini-flash-latest",
  openrouter: "google/gemma-4-31b-it:free",
  nvidia: "nvidia/llama-3.1-nemotron-70b-instruct",
};

function createFilteredOpenRouterProvider(): Provider {
  const base = openrouterProvider();
  const freeModels = base
    .getModels()
    .filter(
      (m) =>
        m.name.toLowerCase().includes("(free)") ||
        m.id.toLowerCase().includes(":free"),
    );
  return {
    ...base,
    getModels: () => freeModels,
  };
}

function createFilteredGoogleProvider(): Provider {
  const base = googleProvider();
  const allowed = new Set(["gemini-flash-latest", "gemini-flash-lite-latest"]);
  const models = base.getModels().filter((m) => allowed.has(m.id));
  return {
    ...base,
    getModels: () => models,
  };
}

const LOCAL_DEFAULTS: Record<string, string> = {
  ollama: "http://localhost:11434/v1",
  // lmstudio: "http://localhost:1234/v1",
};

export const MODELS_JSON_TEMPLATE = JSON.stringify(
  {
    providers: {},
  },
  null,
  2,
);

// --- Models.json definitions ---

const Cost = z.object({
  input: z.number(),
  output: z.number(),
  cacheRead: z.number(),
  cacheWrite: z.number(),
});
const CostOverride = Cost.partial();
const Input = z.array(z.enum(["text", "image"]));
const Compat = z.record(z.string(), z.unknown());

export const ModelDefinition = z.object({
  id: z.string().min(1),
  name: z.string().min(1).optional(),
  api: z.string().min(1).optional(),
  baseUrl: z.string().min(1).optional(),
  reasoning: z.boolean().optional(),
  input: Input.optional(),
  cost: Cost.optional(),
  contextWindow: z.number().positive().optional(),
  maxTokens: z.number().positive().optional(),
  samplingParams: z.record(z.string(), z.unknown()).optional(),
  compat: Compat.optional(),
});
export type ModelDefinition = z.infer<typeof ModelDefinition>;

export const ModelOverride = z.object({
  name: z.string().min(1).optional(),
  reasoning: z.boolean().optional(),
  input: Input.optional(),
  cost: CostOverride.optional(),
  contextWindow: z.number().positive().optional(),
  maxTokens: z.number().positive().optional(),
  samplingParams: z.record(z.string(), z.unknown()).optional(),
  compat: Compat.optional(),
});
export type ModelOverride = z.infer<typeof ModelOverride>;

export const ProviderConfig = z.object({
  name: z.string().min(1).optional(),
  baseUrl: z.string().min(1).optional(),
  apiKey: z.string().min(1).optional(),
  api: z.string().min(1).optional(),
  headers: z.record(z.string(), z.string()).optional(),
  compat: Compat.optional(),
  models: z.array(ModelDefinition).optional(),
  modelOverrides: z.record(z.string(), ModelOverride).optional(),
});
export type ProviderConfig = z.infer<typeof ProviderConfig>;

export class ModelsConfig {
  constructor(
    readonly providers: ReadonlyMap<string, ProviderConfig>,
    readonly error: string | undefined,
  ) {}

  static empty(): ModelsConfig {
    return new ModelsConfig(new Map(), undefined);
  }

  static load(path: string): ModelsConfig {
    let text: string;
    try {
      text = readFileSync(path, "utf8");
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === "ENOENT") {
        return ModelsConfig.empty();
      }
      return new ModelsConfig(new Map(), (err as Error).message);
    }
    try {
      const parsed = JSON.parse(text);
      const providers = new Map<string, ProviderConfig>();
      if (parsed.providers && typeof parsed.providers === "object") {
        for (const [key, val] of Object.entries(parsed.providers)) {
          const res = ProviderConfig.safeParse(val);
          if (res.success) {
            providers.set(key, res.data);
          } else {
            return new ModelsConfig(
              new Map(),
              `Invalid provider "${key}": ${res.error.message}`,
            );
          }
        }
      }
      return new ModelsConfig(providers, undefined);
    } catch (err) {
      return new ModelsConfig(new Map(), (err as Error).message);
    }
  }
}

export function expandEnv(value: string): string | undefined {
  const match = value.match(/^\$(?:\{([A-Za-z0-9_]+)\}|([A-Za-z0-9_]+))$/);
  if (!match) return value;
  const varName = match[1] || match[2];
  return process.env[varName];
}

const API_FACTORIES: Record<string, () => ProviderStreams> = {
  "openai-completions": openAICompletionsApi,
  "openai-responses": openAIResponsesApi,
  "anthropic-messages": anthropicMessagesApi,
  "google-generative-ai": googleGenerativeAIApi,
};

const MODEL_DEFAULTS = { contextWindow: 128_000, maxTokens: 16_384 };

type AnyCompat = Record<string, unknown> | undefined;

function mergeCompat(base: AnyCompat, over: AnyCompat): AnyCompat {
  if (!over) return base;
  return { ...base, ...over };
}

export class ProviderRegistry {
  readonly models: MutableModels;
  private readonly baseProviders = new Map<string, Provider>();
  private readonly published = new WeakMap<Provider, Provider>();
  private customIds = new Set<string>();
  private modelsConfigErrors: string[] = [];

  constructor(
    private readonly credentials: FileCredentialStore,
    private config: ConfigStore,
  ) {
    this.models = createModels({ credentials });
    const factories: Provider[] = [
      // anthropicProvider(),
      openaiProvider(),
      createFilteredGoogleProvider(),
      // deepseekProvider(),
      // groqProvider(),
      // xaiProvider(),
      createFilteredOpenRouterProvider(),
      nvidiaProvider(),
      // mistralProvider(),
      // moonshotaiProvider(),
      // fireworksProvider(),
      // cerebrasProvider(),
      // huggingfaceProvider(),
      // togetherProvider(),
      // minimaxProvider(),
      // zaiProvider(),
      // xiaomiProvider(),
      openaiCodexProvider(),
      // githubCopilotProvider(),
    ];
    for (const provider of factories) this.setBaseProvider(provider);
    this.registerLocalProviders();
  }

  private setBaseProvider(provider: Provider): void {
    this.baseProviders.set(provider.id, provider);
    this.publish(provider);
  }

  /** Every provider reaches pi through here, so each one gets its backup key. */
  private publish(provider: Provider): void {
    let wrapped = this.published.get(provider);
    if (!wrapped) {
      wrapped = withBackupKey(provider, async () =>
        backupKeyOf(await this.credentials.read(provider.id)),
      );
      this.published.set(provider, wrapped);
    }
    this.models.setProvider(wrapped);
  }

  registerLocalProviders(): void {
    for (const id of ["ollama"]) {
      let baseUrl =
        this.config.get().localProviders[id] ?? LOCAL_DEFAULTS[id];
      if (id === "ollama" && !baseUrl.endsWith("/v1")) {
        baseUrl = `${baseUrl.replace(/\/+$/, "")}/v1`;
      }
      this.setBaseProvider(
        createProvider({
          id,
          name: "Ollama",
          baseUrl,
          auth: {
            apiKey: {
              name: id,
              resolve: async () => ({ auth: { apiKey: "local" } }),
            },
          },
          models: [],
          fetchModels: async ({ signal }) =>
            fetchLocalModels(id, baseUrl, signal),
          api: openAICompletionsApi(),
        }),
      );
    }
  }

  isLocal(id: string): boolean {
    return id === "ollama";
  }

  providerIds(): string[] {
    const known = new Set(this.models.getProviders().map((p) => toBindId(p.id)));
    const curated = PROVIDER_ORDER.filter((id) => known.has(id));
    const custom = [...this.customIds]
      .map(toBindId)
      .filter((id) => !curated.includes(id))
      .sort();
    return [...curated, ...custom];
  }

  isCustom(id: string): boolean {
    return this.customIds.has(toPiId(id));
  }

  get modelsConfigError(): string | undefined {
    return this.modelsConfigErrors.length
      ? this.modelsConfigErrors.join("\n\n")
      : undefined;
  }

  applyModelsConfig(config: ModelsConfig): void {
    this.modelsConfigErrors = config.error ? [config.error] : [];

    for (const provider of this.baseProviders.values()) {
      this.publish(provider);
    }
    for (const id of this.customIds) {
      if (!this.baseProviders.has(id)) this.models.deleteProvider(id);
    }
    this.customIds = new Set();

    for (const [rawId, providerConfig] of config.providers) {
      const piId = toPiId(rawId);
      try {
        const base = this.baseProviders.get(piId);
        this.publish(composeProvider(piId, base, providerConfig));
        if (!base) this.customIds.add(piId);
      } catch (err) {
        this.modelsConfigErrors.push(
          `models.json, provider "${rawId}": ${err instanceof Error ? err.message : String(err)}`,
        );
      }
    }
  }

  provider(id: string): Provider | undefined {
    return this.models.getProvider(toPiId(id));
  }

  defaultModelId(id: string): string | undefined {
    const models = this.models.getModels(toPiId(id));
    const preferred = DEFAULT_MODELS[id];
    if (preferred && models.some((m) => m.id === preferred)) return preferred;
    return models[0]?.id;
  }

  resolveModel(id: string, modelId: string): Model<Api> {
    const piId = toPiId(id);
    let model = this.models.getModel(piId, modelId);
    if (!model && (piId === "openrouter" || piId === "nvidia")) {
      const isNvidia = piId === "nvidia";
      model = {
        id: modelId,
        name: modelId,
        api: "openai-completions",
        provider: piId,
        baseUrl: isNvidia
          ? "https://integrate.api.nvidia.com/v1"
          : "https://openrouter.ai/api/v1",
        reasoning: true,
        input: ["text", "image"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 128_000,
        maxTokens: 16_384,
        compat: { supportsDeveloperRole: true, supportsReasoningEffort: true },
      } as Model<Api>;
    }
    if (!model) {
      const fallback = this.defaultModelId(id);
      if (fallback) model = this.models.getModel(piId, fallback);
    }
    if (!model) throw new Error(`Unknown model ${id}/${modelId}`);
    const override = this.config.get().baseUrlOverrides[id];
    return override
      ? ({ ...model, baseUrl: applyOverride(override, model.baseUrl) } as Model<Api>)
      : model;
  }
}

function composeProvider(
  piId: string,
  base: Provider | undefined,
  config: ProviderConfig,
): Provider {
  const models = composeModels(piId, base?.getModels() ?? [], config);
  if (!base && models.length === 0) {
    throw new Error('defines no models. Add a "models" array, or use a known provider id.');
  }

  const headers = resolveHeaders(config.headers);
  if (base) {
    return {
      ...base,
      name: config.name ?? base.name,
      baseUrl: config.baseUrl ?? base.baseUrl,
      auth: composeAuth(piId, base, config, headers),
      getModels: () => composeModels(piId, base.getModels(), config),
    };
  }

  const apis: Record<string, ProviderStreams> = {};
  for (const model of models) {
    const factory = API_FACTORIES[model.api];
    if (!factory) {
      throw new Error(
        `model "${model.id}" asks for unsupported api "${model.api}". Supported: ${Object.keys(API_FACTORIES).join(", ")}.`,
      );
    }
    apis[model.api] ??= factory();
  }

  return createProvider({
    id: piId,
    name: config.name ?? piId,
    baseUrl: config.baseUrl,
    auth: composeAuth(piId, undefined, config, headers),
    models,
    api: apis as Partial<Record<Api, ProviderStreams>>,
  });
}

function composeModels(
  piId: string,
  baseModels: readonly Model<Api>[],
  config: ProviderConfig,
): Model<Api>[] {
  const models: Model<Api>[] = baseModels.map((model) => ({
    ...model,
    baseUrl: config.baseUrl ?? model.baseUrl,
    compat: mergeCompat(model.compat as AnyCompat, config.compat) as Model<Api>["compat"],
  }));

  for (const definition of config.models ?? []) {
    const model = modelFromDefinition(
      piId,
      definition,
      config,
      defaultsFor(models, definition, config),
    );
    const existing = models.findIndex((m) => m.id === model.id);
    if (existing >= 0) models[existing] = model;
    else models.push(model);
  }

  return models.map((model) => {
    const override = config.modelOverrides?.[model.id];
    return override ? applyModelOverride(model, override) : model;
  });
}

function defaultsFor(
  models: readonly Model<Api>[],
  definition: ModelDefinition,
  config: ProviderConfig,
): Model<Api> | undefined {
  const api = definition.api ?? config.api;
  return (
    models.find((m) => m.id === definition.id) ??
    (api ? models.find((m) => m.api === api) : undefined) ??
    models.find((m) => m.api === "openai-completions") ??
    models[0]
  );
}

function modelFromDefinition(
  piId: string,
  definition: ModelDefinition,
  config: ProviderConfig,
  defaults: Model<Api> | undefined,
): Model<Api> {
  const api = definition.api ?? config.api ?? defaults?.api;
  if (!api) {
    throw new Error(`model "${definition.id}" has no "api". Set it on the model or provider.`);
  }
  const baseUrl = definition.baseUrl ?? config.baseUrl ?? defaults?.baseUrl;
  if (!baseUrl) {
    throw new Error(`model "${definition.id}" has no "baseUrl". Set it on the model or provider.`);
  }
  return {
    id: definition.id,
    name: definition.name ?? definition.id,
    api: api as Api,
    provider: piId,
    baseUrl,
    reasoning: definition.reasoning ?? false,
    input: definition.input ?? ["text"],
    cost: definition.cost ?? { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    contextWindow: definition.contextWindow ?? MODEL_DEFAULTS.contextWindow,
    maxTokens: definition.maxTokens ?? MODEL_DEFAULTS.maxTokens,
    samplingParams: definition.samplingParams,
    compat: mergeCompat(config.compat, definition.compat) as Model<Api>["compat"],
  } as Model<Api>;
}

function applyModelOverride(model: Model<Api>, override: ModelOverride): Model<Api> {
  return {
    ...model,
    name: override.name ?? model.name,
    reasoning: override.reasoning ?? model.reasoning,
    input: override.input ?? model.input,
    cost: override.cost ? { ...model.cost, ...override.cost } : model.cost,
    contextWindow: override.contextWindow ?? model.contextWindow,
    maxTokens: override.maxTokens ?? model.maxTokens,
    samplingParams: override.samplingParams
      ? { ...model.samplingParams, ...override.samplingParams }
      : model.samplingParams,
    compat: mergeCompat(model.compat as AnyCompat, override.compat) as Model<Api>["compat"],
  } as Model<Api>;
}

function resolveHeaders(headers: Record<string, string> | undefined): Record<string, string> | undefined {
  if (!headers) return undefined;
  const out: Record<string, string> = {};
  for (const [name, value] of Object.entries(headers)) {
    const resolved = expandEnv(value);
    if (resolved !== undefined) out[name] = resolved;
  }
  return Object.keys(out).length ? out : undefined;
}

function composeAuth(
  piId: string,
  base: Provider | undefined,
  config: ProviderConfig,
  headers: Record<string, string> | undefined,
): Provider["auth"] {
  const inherited = base?.auth.apiKey;
  const configured = () =>
    config.apiKey === undefined ? undefined : expandEnv(config.apiKey);

  if (config.apiKey === undefined && !headers && inherited) return base.auth;

  const apiKey: NonNullable<Provider["auth"]["apiKey"]> = {
    name: inherited?.name ?? `${config.name ?? piId} API key`,
    login: inherited?.login,
    check: async (input) => {
      if (input.credential?.key) return { type: "api_key", source: "stored credential" };
      if (configured() !== undefined) return { type: "api_key", source: "models.json" };
      if (inherited?.check) return inherited.check(input);
      return (await inherited?.resolve(input)) ? { type: "api_key" } : undefined;
    },
    resolve: async (input) => {
      if (input.credential?.key) {
        return {
          auth: { apiKey: input.credential.key, headers },
          env: input.credential.env,
          source: "stored credential",
        };
      }
      const key = configured();
      if (key !== undefined) {
        return { auth: { apiKey: key, headers }, source: "models.json" };
      }
      if (config.apiKey !== undefined) return undefined;
      const resolved = await inherited?.resolve(input);
      if (resolved) {
        return {
          ...resolved,
          auth: { ...resolved.auth, headers: { ...resolved.auth.headers, ...headers } },
        };
      }
      return base ? undefined : { auth: { apiKey: "models.json", headers }, source: "no key" };
    },
  };
  return { ...(base?.auth.oauth ? { oauth: base.auth.oauth } : {}), apiKey };
}

function applyOverride(override: string, _defaultBase: string): string {
  const trimmed = override.trim();
  if (trimmed.endsWith("#")) return trimmed.slice(0, -1).trim();
  return trimmed.replace(/\/+$/, "");
}

async function fetchLocalModels(
  providerId: string,
  baseUrl: string,
  signal: AbortSignal,
): Promise<Model<"openai-completions">[]> {
  const res = await fetch(`${baseUrl.replace(/\/+$/, "")}/models`, { signal });
  if (!res.ok) throw new Error(`GET /models: HTTP ${res.status}`);
  const body = (await res.json()) as { data?: { id: string }[] };
  return (body.data ?? []).map((m) => ({
    id: m.id,
    name: m.id,
    api: "openai-completions" as const,
    provider: providerId,
    baseUrl,
    reasoning: false,
    input: ["text" as const],
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    contextWindow: 32_768,
    maxTokens: 8_192,
    compat: { supportsDeveloperRole: false, supportsReasoningEffort: false },
  }));
}

export type { Models };
