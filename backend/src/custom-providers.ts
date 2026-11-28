// Custom OpenAI-compatible providers live in Bind's own models.json, in pi's
// format. The key is never written there: it goes to credentials.json, the
// same store as every other provider. Pure functions only, so the file is
// easy to test; main.ts does the reads and writes.
import { ProviderConfig } from "./providers.js";

export interface CustomProviderInput {
  name: string;
  baseUrl: string;
  models: string[];
}

/** Turns "Team Gateway" into "team-gateway". */
export function slugifyProviderId(name: string): string {
  return name
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 40);
}

function parseRoot(existing: string | undefined): Record<string, unknown> {
  if (existing === undefined || existing.trim() === "") return {};
  let parsed: unknown;
  try {
    parsed = JSON.parse(existing);
  } catch {
    throw new Error("models.json is not valid JSON. Fix it with Edit models.json first");
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error("models.json must contain a JSON object");
  }
  return parsed as Record<string, unknown>;
}

function providersOf(root: Record<string, unknown>): Record<string, unknown> {
  const value = root.providers;
  return value && typeof value === "object" && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};
}

/**
 * Returns the models.json text with one new custom provider added. Add-only:
 * it refuses an id that is already in the file, so it never replaces a
 * hand-edited entry.
 */
export function addCustomProvider(
  existing: string | undefined,
  id: string,
  input: CustomProviderInput,
): string {
  const root = parseRoot(existing);
  const providers = providersOf(root);
  if (Object.hasOwn(providers, id)) {
    throw new Error(`A provider called "${id}" already exists`);
  }
  const entry = ProviderConfig.parse({
    name: input.name,
    baseUrl: input.baseUrl,
    api: "openai-completions",
    models: input.models.map((modelId) => ({ id: modelId, name: modelId })),
  });
  root.providers = { ...providers, [id]: entry };
  return `${JSON.stringify(root, null, 2)}\n`;
}

/** Returns the models.json text with one provider removed. */
export function removeCustomProvider(existing: string | undefined, id: string): string {
  const root = parseRoot(existing);
  const providers = { ...providersOf(root) };
  delete providers[id];
  root.providers = providers;
  return `${JSON.stringify(root, null, 2)}\n`;
}
