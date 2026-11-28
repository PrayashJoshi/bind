import { z } from "zod";
import type { Message, UserMessage } from "@earendil-works/pi-ai";
export type { FileEntry, SessionEntry, SessionHeader } from "@earendil-works/pi-coding-agent";

export const PROTOCOL_VERSION = 2;

export const RpcError = {
  parseError: -32700,
  invalidRequest: -32600,
  methodNotFound: -32601,
  invalidParams: -32602,
  internalError: -32603,
  providerAuth: -32001,
  providerRateLimit: -32002,
  providerUnavailable: -32003,
  notConfigured: -32004,
} as const;

export type RpcErrorCode = (typeof RpcError)[keyof typeof RpcError];

// ---------------------------------------------------------------------------
// Transcript messages (shell <-> backend)

const Block = z.looseObject({ type: z.string() });

const UserShape = z.looseObject({
  role: z.literal("user"),
  content: z.union([z.string(), z.array(Block)]),
  timestamp: z.number(),
});

export const PiUserMessage = UserShape;
export type PiUserMessage = UserMessage;

export const PiMessage = z.discriminatedUnion("role", [
  UserShape,
  z.looseObject({
    role: z.literal("assistant"),
    content: z.array(Block),
    api: z.string(),
    provider: z.string(),
    model: z.string(),
    usage: z.looseObject({}),
    stopReason: z.string(),
    timestamp: z.number(),
  }),
  z.looseObject({
    role: z.literal("toolResult"),
    toolCallId: z.string(),
    toolName: z.string(),
    content: z.array(Block),
    isError: z.boolean(),
    timestamp: z.number(),
  }),
]);

export type PiMessage = Message;

export const WireToolDef = z.object({
  name: z.string(),
  description: z.string().default(""),
  inputSchema: z.record(z.string(), z.any()),
});
export type WireToolDef = z.infer<typeof WireToolDef>;

export interface ModelSummary {
  id: string;
  name: string;
  reasoning: boolean;
  contextWindow: number;
  maxTokens: number;
  vision: boolean;
}

export interface ProviderSummary {
  id: string;
  name: string;
  models: ModelSummary[];
  defaultModel?: string;
  auth: {
    kind: "api-key" | "oauth" | "none";
    oauthAvailable: boolean;
    oauthLabel?: string;
    signedIn: boolean;
    configured: boolean;
    source?: string;
    /** Bind's credential file holds an API key for this provider. */
    hasStoredKey: boolean;
    hasBackupKey: boolean;
  };
  isLocal: boolean;
  custom: boolean;
  baseUrlOverride?: string;
  localUrl?: string;
}

// ---------------------------------------------------------------------------
// RPC Request & Notification Schemas

export const PingParams = z.object({});
export type PingParams = z.infer<typeof PingParams>;

export const ProvidersListParams = z.object({});
export type ProvidersListParams = z.infer<typeof ProvidersListParams>;

const KeySlot = z.enum(["primary", "backup"]).default("primary");

export const CredentialsSetParams = z
  .object({
    providerId: z.string(),
    slot: KeySlot,
    apiKey: z.string().optional(),
    key: z.string().optional(),
  })
  .refine((data) => data.apiKey !== undefined || data.key !== undefined, {
    message: "Either apiKey or key is required",
  });
export type CredentialsSetParams = z.infer<typeof CredentialsSetParams>;

export const CredentialsGetParams = z.object({
  providerId: z.string(),
});
export type CredentialsGetParams = z.infer<typeof CredentialsGetParams>;

/** Removing the primary key removes its backup too. */
export const CredentialsDeleteParams = z.object({
  providerId: z.string(),
  slot: KeySlot,
});
export type CredentialsDeleteParams = z.infer<typeof CredentialsDeleteParams>;

export const ConfigSetBaseUrlParams = z.object({
  providerId: z.string(),
  baseUrl: z.string().nullable().default(null),
});
export type ConfigSetBaseUrlParams = z.infer<typeof ConfigSetBaseUrlParams>;

export const ConfigSetLocalUrlParams = z.object({
  providerId: z.enum(["ollama", "lmstudio"]),
  baseUrl: z.string(),
});
export type ConfigSetLocalUrlParams = z.infer<typeof ConfigSetLocalUrlParams>;

/** Add-only: the id is made from the name, and a taken id is refused. */
export const CustomProviderSaveParams = z.object({
  name: z.string().trim().min(1),
  baseUrl: z
    .string()
    .trim()
    .refine((url) => /^https?:\/\/[^\s/]+/i.test(url), "Base URL must start with http:// or https://"),
  models: z.array(z.string().trim().min(1)).min(1),
  apiKey: z.string().min(1).optional(),
  backupApiKey: z.string().min(1).optional(),
});
export type CustomProviderSaveParams = z.infer<typeof CustomProviderSaveParams>;

export interface CustomProviderSaveResult {
  id: string;
}

export const CustomProviderDeleteParams = z.object({
  id: z.string(),
});
export type CustomProviderDeleteParams = z.infer<typeof CustomProviderDeleteParams>;

export const ConfigModelsFileParams = z.object({
  create: z.boolean().default(false),
});
export type ConfigModelsFileParams = z.infer<typeof ConfigModelsFileParams>;

export const ModelsRefreshParams = z.object({
  providerId: z.string().optional(),
});
export type ModelsRefreshParams = z.infer<typeof ModelsRefreshParams>;

export const PromptsComposeParams = z.object({
  mixins: z.array(z.string()).default([]),
  hasReadTool: z.boolean().default(false),
});
export type PromptsComposeParams = z.infer<typeof PromptsComposeParams>;

export const CompleteParams = z.object({
  providerId: z.string(),
  model: z.string(),
  system: z.string().optional(),
  prompt: z.string().optional(),
  messages: z.array(z.any()).optional(),
  maxTokens: z.number().positive().optional(),
  baseUrl: z.string().optional(),
  apiKey: z.string().optional(),
});
export type CompleteParams = z.infer<typeof CompleteParams>;

export const ChatParams = z.object({
  providerId: z.string(),
  model: z.string(),
  system: z.string().optional(),
  sessionId: z.string(),
  user: PiUserMessage,
  display: z.record(z.string(), z.unknown()).optional(),
  tools: z.array(WireToolDef).default([]),
  maxTokens: z.number().positive().default(16384),
  reasoning: z.enum(["off", "low", "medium", "high"]).optional(),
  maxIterations: z.number().positive().default(25),
  /** Takes over the send when the model above has finally failed. */
  fallback: z.object({ providerId: z.string(), model: z.string() }).optional(),
});
export type ChatParams = z.infer<typeof ChatParams>;

export const ChatFollowUpParams = z.object({
  sessionId: z.string(),
  user: PiUserMessage,
  display: z.record(z.string(), z.unknown()).optional(),
});
export type ChatFollowUpParams = z.infer<typeof ChatFollowUpParams>;

export const CancelRequestParams = z.object({
  id: z.string(),
});
export type CancelRequestParams = z.infer<typeof CancelRequestParams>;

export const WebSearchParams = z.object({
  queries: z.array(z.string()).min(1).max(5),
  contextSize: z.enum(["low", "medium", "high"]).default("medium"),
});
export type WebSearchParams = z.infer<typeof WebSearchParams>;

export const OAuthLoginParams = z.object({
  providerId: z.string(),
});
export type OAuthLoginParams = z.infer<typeof OAuthLoginParams>;

// ---------------------------------------------------------------------------
// Result Types

export interface PingResult {
  protocol: number;
  backend: string;
}

export interface ProvidersListResult {
  providers: ProviderSummary[];
  modelsConfigError?: string;
}

export interface CompleteResult {
  text?: string;
  stopReason: string;
}

export interface ChatFollowUpResult {
  queued: boolean;
}

export interface ChatResult {
  stopReason: string;
}

export interface ModelsRefreshResult {
  models: ModelSummary[];
}

export interface ConfigModelsFileResult {
  path: string;
  exists: boolean;
  error?: string;
}

export interface PromptsComposeResult {
  prompt: string;
}

export type OAuthLoginResult = Record<string, unknown>;
