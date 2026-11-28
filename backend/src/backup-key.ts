// A provider's second API key. When one key is rate limited or refused before the
// reply starts, the same request is sent again with the other, so neither pi nor
// the chat sees a failure.
import {
  createAssistantMessageEventStream,
  type Api,
  type AssistantMessage,
  type AssistantMessageEvent,
  type AssistantMessageEventStream,
  type Credential,
  type Model,
  type Provider,
  type StreamOptions,
} from "@earendil-works/pi-ai";
import { isKeyRefusal } from "./provider-errors.js";

/** Where the backup sits in a stored api_key credential's `env`. */
const BACKUP_KEY_ENV = "BIND_BACKUP_API_KEY";

/** How long the backup goes first after the main key is refused, to spare a wasted request. */
const BACKUP_FIRST_MS = 10 * 60_000;
const backupFirstUntil = new Map<string, number>();

export function backupKeyOf(credential: Credential | undefined): string | undefined {
  return credential?.type === "api_key" ? credential.env?.[BACKUP_KEY_ENV] : undefined;
}

/** The credential with its backup key set, or removed when `key` is undefined. */
export function withBackupCredential(
  credential: Extract<Credential, { type: "api_key" }>,
  key: string | undefined,
): Credential {
  const { [BACKUP_KEY_ENV]: _previous, ...rest } = credential.env ?? {};
  const env = key === undefined ? rest : { ...rest, [BACKUP_KEY_ENV]: key };
  const { env: _env, ...bare } = credential;
  return Object.keys(env).length ? { ...bare, env } : bare;
}

export function withBackupKey(
  provider: Provider,
  readBackup: () => Promise<string | undefined>,
): Provider {
  return {
    ...provider,
    stream: (model, context, options) =>
      sendWithBackup(provider.id, model, options, readBackup, (o) =>
        provider.stream(model, context, o as typeof options),
      ),
    streamSimple: (model, context, options) =>
      sendWithBackup(provider.id, model, options, readBackup, (o) =>
        provider.streamSimple(model, context, o as typeof options),
      ),
  };
}

function sendWithBackup(
  providerId: string,
  model: Model<Api>,
  options: StreamOptions | undefined,
  readBackup: () => Promise<string | undefined>,
  send: (options: StreamOptions | undefined) => AssistantMessageEventStream,
): AssistantMessageEventStream {
  const out = createAssistantMessageEventStream();

  const run = async () => {
    const main = options?.apiKey;
    const backup = main ? await readBackup() : undefined;
    let keys: (string | undefined)[] = [main];
    if (backup && backup !== main) {
      keys = Date.now() < (backupFirstUntil.get(providerId) ?? 0) ? [backup, main] : [main, backup];
    }

    for (let i = 0; i < keys.length; i++) {
      const last = i === keys.length - 1;
      // With another key waiting, switch at once instead of retrying this one.
      const attempt = send(
        keys.length === 1 ? options : { ...options, apiKey: keys[i], ...(last ? {} : { maxRetries: 0 }) },
      );
      // "start" is held until something follows it, so a refused request leaves no trace.
      let start: AssistantMessageEvent | undefined;
      let replied = false;
      let switching = false;
      for await (const event of attempt) {
        if (event.type === "start" && !replied) {
          start = event;
          continue;
        }
        if (
          event.type === "error" &&
          !last &&
          !replied &&
          !options?.signal?.aborted &&
          isKeyRefusal(event.error.errorMessage)
        ) {
          switching = true;
          break;
        }
        if (start) out.push(start);
        start = undefined;
        replied = true;
        out.push(event);
      }
      if (!switching) break;
      if (keys[i] === main) backupFirstUntil.set(providerId, Date.now() + BACKUP_FIRST_MS);
      else backupFirstUntil.delete(providerId);
    }
    out.end();
  };

  run().catch((error) => {
    const reason = options?.signal?.aborted ? "aborted" : "error";
    const message: AssistantMessage = {
      role: "assistant",
      content: [],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: {
        input: 0,
        output: 0,
        cacheRead: 0,
        cacheWrite: 0,
        totalTokens: 0,
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
      },
      stopReason: reason,
      errorMessage: error instanceof Error ? error.message : String(error),
      timestamp: Date.now(),
    };
    out.push({ type: "error", reason, error: message });
    out.end();
  });

  return out;
}
