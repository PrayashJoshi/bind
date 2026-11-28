// Live web search through the user's ChatGPT (Codex) subscription.
//
// Each query is its own small Codex request with OpenAI's hosted web_search tool, so any chat
// model, local ones included, can search. The request code is pi-codex-search's, pinned in
// package.json; it is called directly rather than loaded as a pi extension, because the
// extension and `pi install` read the user's ~/.pi. Credentials come from Bind's own store.
import { createTransport } from "pi-codex-search/src/transport.ts";
import { runResponsesSearch } from "pi-codex-search/src/modes/responses.ts";
import type { CodexWebSearchResult } from "pi-codex-search/src/modes/types.ts";

export type SearchContextSize = "low" | "medium" | "high";

export interface WebSearchAuth {
  token: string;
  accountId: string;
}

export interface WebSource {
  title?: string;
  url: string;
}

export interface QueryOutcome {
  query: string;
  text: string;
  sources: WebSource[];
  /** Searches and page opens the search model made for this query. */
  actions: number;
  error?: string;
}

export interface WebSearchProgress {
  done: number;
  total: number;
  sources: number;
  query: string;
  failed: boolean;
}

export interface WebSearchDeps {
  auth: () => Promise<WebSearchAuth | undefined>;
  model: () => string | undefined;
  fetchImpl?: typeof fetch;
  now?: () => number;
}

export const MAX_QUERIES = 5;
const QUERY_TIMEOUT_MS = 60_000;
const CACHE_TTL_MS = 10 * 60_000;
const CACHE_LIMIT = 64;

export class WebSearchUnavailable extends Error {}

export class WebSearch {
  private readonly cache = new Map<string, { at: number; outcome: QueryOutcome }>();
  private readonly inFlight = new Map<string, Promise<QueryOutcome>>();
  private readonly fetchImpl: typeof fetch;
  private readonly now: () => number;

  constructor(private readonly deps: WebSearchDeps) {
    this.fetchImpl = lowReasoning(deps.fetchImpl ?? globalThis.fetch.bind(globalThis));
    this.now = deps.now ?? Date.now;
  }

  /** Runs every query at once. A failed query is reported in its outcome, not thrown. */
  async run(
    rawQueries: string[],
    size: SearchContextSize,
    signal: AbortSignal,
    onProgress: (progress: WebSearchProgress) => void,
  ): Promise<{ model: string; outcomes: QueryOutcome[] }> {
    const queries = [...new Set(rawQueries.map((q) => q.trim()).filter(Boolean))].slice(0, MAX_QUERIES);
    if (queries.length === 0) throw new Error("web search needs at least one query");
    const auth = await this.deps.auth();
    const model = this.deps.model();
    if (!auth || !model) {
      throw new WebSearchUnavailable("Web search needs a ChatGPT sign-in: Settings > AI Models > OpenAI Codex.");
    }
    const transport = createTransport({ token: auth.token, accountId: auth.accountId, fetchImpl: this.fetchImpl });

    let done = 0;
    let sources = 0;
    const outcomes = await Promise.all(
      queries.map(async (query) => {
        const outcome = await this.one(query, size, model, transport, signal);
        done++;
        sources += outcome.sources.length;
        onProgress({ done, total: queries.length, sources, query, failed: outcome.error !== undefined });
        return outcome;
      }),
    );
    return { model, outcomes };
  }

  private one(
    query: string,
    size: SearchContextSize,
    model: string,
    transport: ReturnType<typeof createTransport>,
    signal: AbortSignal,
  ): Promise<QueryOutcome> {
    const key = `${model}\n${size}\n${query.toLowerCase()}`;
    const cached = this.cache.get(key);
    if (cached && this.now() - cached.at < CACHE_TTL_MS) return Promise.resolve(cached.outcome);
    // The same query from two calls at once shares one request.
    const running = this.inFlight.get(key);
    if (running) return running;

    const task = (async (): Promise<QueryOutcome> => {
      try {
        const result = await runResponsesSearch({
          query,
          model,
          transport,
          // Live only. Cached or indexed results can be stale, and the model doesn't get to choose.
          externalWebAccess: true,
          searchContextSize: size,
          signal: AbortSignal.any([signal, AbortSignal.timeout(QUERY_TIMEOUT_MS)]),
        });
        const outcome = toOutcome(query, result);
        this.remember(key, outcome);
        return outcome;
      } catch (error) {
        if (signal.aborted) throw error;
        const message = error instanceof Error ? error.message : String(error);
        return { query, text: "", sources: [], actions: 0, error: message };
      } finally {
        this.inFlight.delete(key);
      }
    })();
    this.inFlight.set(key, task);
    return task;
  }

  private remember(key: string, outcome: QueryOutcome): void {
    this.cache.delete(key);
    this.cache.set(key, { at: this.now(), outcome });
    while (this.cache.size > CACHE_LIMIT) this.cache.delete(this.cache.keys().next().value!);
  }
}

function toOutcome(query: string, result: CodexWebSearchResult): QueryOutcome {
  return {
    query,
    text: result.text.trim(),
    sources: result.citations.map((c) => ({ title: c.title, url: c.url })),
    actions: result.searchCalls.length,
  };
}

/**
 * The search runs on the subscription, so it should cost and wait as little as it can. The
 * library has no reasoning option, so this adds one to each request it sends.
 */
export function lowReasoning(fetchImpl: typeof fetch): typeof fetch {
  const wrapped = (input: Parameters<typeof fetch>[0], init?: Parameters<typeof fetch>[1]) => {
    if (init?.method === "POST" && typeof init.body === "string") {
      try {
        const body = JSON.parse(init.body) as Record<string, unknown>;
        if (Array.isArray(body.tools) && body.reasoning === undefined) {
          body.reasoning = { effort: "low" };
          init = { ...init, body: JSON.stringify(body) };
        }
      } catch {
        // Not JSON: send it as it is.
      }
    }
    return fetchImpl(input, init);
  };
  return wrapped as typeof fetch;
}

/** The ChatGPT account id inside the access token, for when the stored credential lacks one. */
export function accountIdFromToken(token: string): string | undefined {
  const payload = token.split(".")[1];
  if (!payload) return undefined;
  try {
    const claims = JSON.parse(Buffer.from(payload, "base64url").toString("utf8")) as Record<string, unknown>;
    const auth = claims["https://api.openai.com/auth"] as { chatgpt_account_id?: unknown } | undefined;
    return typeof auth?.chatgpt_account_id === "string" && auth.chatgpt_account_id ? auth.chatgpt_account_id : undefined;
  } catch {
    return undefined;
  }
}
