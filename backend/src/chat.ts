import type {
  Api,
  AssistantMessage,
  ImageContent,
  Message,
  Model,
  TextContent,
  ThinkingLevel,
  UserMessage,
} from "@earendil-works/pi-ai";
import type {
  AgentSession,
  ModelRuntime,
  ToolDefinition,
} from "@earendil-works/pi-coding-agent";
import { createContainedSession } from "./harness.js";
import { failureKind } from "./provider-errors.js";
import { DISPLAY_ENTRY, noteSettings, openChatSession } from "./session.js";

export interface ChatRun {
  id: string;
  sessionId: string;
  model: Model<Api>;
  /** Takes over the send when `model` has finally failed. */
  fallback?: Model<Api>;
  system: string;
  user: UserMessage;
  display?: Record<string, unknown>;
  tools: { name: string; description: string; inputSchema: Record<string, unknown> }[];
  maxTokens: number;
  reasoning?: ThinkingLevel;
  maxIterations: number;
}

export interface ChatEnvironment {
  runtime: ModelRuntime;
  chatsDir: string;
  skillsDir: string;
  harnessDir: string;
}

export interface ChatCallbacks {
  notify(method: string, params: Record<string, unknown>): void;
  executeTool(
    name: string,
    args: Record<string, unknown>,
    callId: string,
    signal?: AbortSignal,
  ): Promise<{ content: string; isError: boolean; denied?: boolean }>;
}

/** The stop reason of a run ended by the per-send response limit. */
export const TURN_LIMIT = "turn_limit";

interface LiveChat {
  session: AgentSession;
  /** Display records of user messages not yet in the transcript, oldest first. */
  displays: (Record<string, unknown> | undefined)[];
}

const liveChats = new Map<string, LiveChat>();

/**
 * Gemini's passing failures reach pi in words its retry rules don't know: a connection that
 * ended mid-chunk, and a finish reason pi can't map. This runs before pi decides whether to
 * retry, and uses words they do.
 */
function markDroppedStream(message: AssistantMessage): void {
  if (message.stopReason === "error" && /Incomplete JSON segment|MALFORMED_RESPONSE/.test(message.errorMessage ?? "")) {
    message.errorMessage = `Stream was interrupted (${message.errorMessage})`;
  }
}

function splitUserContent(user: UserMessage): {
  text: string;
  images: ImageContent[];
} {
  if (typeof user.content === "string") return { text: user.content, images: [] };
  const blocks = user.content as (TextContent | ImageContent)[];
  return {
    text: blocks
      .filter((b): b is TextContent => b.type === "text")
      .map((b) => b.text)
      .join("\n"),
    images: blocks.filter((b): b is ImageContent => b.type === "image"),
  };
}

const FAILURE_PHRASES = {
  auth: "refused the sign-in or API key",
  limit: "hit its usage limit",
  unavailable: "was unavailable",
  other: "failed",
} as const;

/** The line the shell shows where the fallback took over. It must hold even if that fails too. */
function fallbackNote(from: Model<Api>, to: Model<Api>, failure: string | undefined): string {
  const name = (m: Model<Api>) => (from.name === to.name ? `${m.name} (${m.provider})` : m.name);
  return `${name(from)} ${FAILURE_PHRASES[failureKind(failure)]}. Switched to ${name(to)}.`;
}

/** Queues a message on the chat's running session. False when that chat has no run. */
export async function queueFollowUp(
  sessionId: string,
  user: UserMessage,
  display?: Record<string, unknown>,
): Promise<boolean> {
  const live = liveChats.get(sessionId);
  if (!live) return false;
  const { text, images } = splitUserContent(user);
  live.displays.push(display);
  await live.session.followUp(text, images);
  return true;
}

/**
 * Runs one send on pi's session harness. Tools execute in Swift through tool/execute.
 * A session lives for one run, so each send carries its own system prompt and skills.
 */
export async function runChat(
  env: ChatEnvironment,
  run: ChatRun,
  signal: AbortSignal,
  callbacks: ChatCallbacks,
): Promise<string> {
  const { notify } = callbacks;
  const token = run.id;

  const tools: ToolDefinition[] = run.tools.map((t) => ({
    name: t.name,
    label: t.name,
    description: t.description,
    parameters: t.inputSchema as unknown as ToolDefinition["parameters"],
    executionMode: "sequential",
    execute: async (toolCallId, params, toolSignal) => {
      const result = await callbacks.executeTool(
        t.name,
        (params ?? {}) as Record<string, unknown>,
        toolCallId,
        toolSignal ?? signal,
      );
      return {
        content: [{ type: "text", text: result.content }],
        details: result.denied ? { denied: true } : undefined,
        isError: result.isError,
      };
    },
  }));

  const manager = openChatSession(env.chatsDir, run.sessionId, env.skillsDir);
  const thinkingLevel = run.reasoning ?? "off";
  const entriesBefore = manager.getEntries().length;
  noteSettings(manager, run.model.provider, run.model.id, thinkingLevel);

  // pi sizes requests from the model; this keeps Bind's own output cap.
  const capped = (model: Model<Api>): Model<Api> => ({
    ...model,
    maxTokens: Math.min(model.maxTokens, run.maxTokens),
  });

  const session = await createContainedSession({
    harnessDir: env.harnessDir,
    skillsDir: env.skillsDir,
    runtime: env.runtime,
    model: capped(run.model),
    // With somewhere else to go, one retry is enough before leaving a model that keeps failing.
    ...(run.fallback ? { retryLimit: 1 } : {}),
    thinkingLevel,
    systemPrompt: run.system,
    tools,
    sessionManager: manager,
  });
  const live: LiveChat = { session, displays: [run.display] };
  liveChats.set(run.sessionId, live);

  let thinkingStart: number | undefined;
  let thinkingSeconds: number | undefined;
  const endThinking = () => {
    if (thinkingStart === undefined) return;
    thinkingSeconds = (performance.now() - thinkingStart) / 1000;
    thinkingStart = undefined;
  };

  // pi persists a message after telling listeners about it, so entries are sent a microtask
  // later, in file order.
  let sent = entriesBefore;
  let pendingThinking: number | undefined;
  let heldFailure: unknown;
  let usingFallback = false;
  let pendingNote: string | undefined;
  const sendEntry = (entry: unknown) => notify("chat/entry", { token, entry });
  if (entriesBefore === 0) sendEntry(manager.getHeader());
  const flush = () => {
    for (;;) {
      const entries = manager.getEntries();
      if (sent >= entries.length) return;
      const entry = entries[sent++]!;
      if (entry.type !== "message") {
        sendEntry(entry);
        continue;
      }
      const message = entry.message as Message;
      if (heldFailure) {
        // Nothing retried it and the chat moved on: it stays in place, and doesn't fail the run.
        sendEntry(heldFailure);
        heldFailure = undefined;
      }
      if (message.role === "assistant" && message.stopReason === "error") {
        // Held back: a retry replaces it, and only a final failure reaches the shell.
        heldFailure = entry;
        continue;
      }
      sendEntry(entry);
      if (message.role === "user") {
        const display = live.displays.shift();
        if (display) {
          manager.appendCustomEntry(DISPLAY_ENTRY, { ...display, targetId: entry.id });
        }
      } else if (message.role === "assistant" && (pendingThinking !== undefined || pendingNote)) {
        manager.appendCustomEntry(DISPLAY_ENTRY, {
          targetId: entry.id,
          ...(pendingThinking !== undefined ? { thinkingSeconds: pendingThinking } : {}),
          ...(pendingNote ? { metadata: { modelNote: pendingNote } } : {}),
        });
        pendingThinking = undefined;
        pendingNote = undefined;
      }
    }
  };
  // Throttle toolcall argument preview events to 1 update per 80ms per callId
  const toolcallInterval = 80;
  const lastToolcallSent = new Map<string, number>();
  const sendToolcall = (partial: AssistantMessage, index: number, done: boolean) => {
    const block = partial.content[index];
    if (!block || block.type !== "toolCall" || !block.id) return;
    const now = Date.now();
    if (!done && now - (lastToolcallSent.get(block.id) ?? 0) < toolcallInterval) return;
    lastToolcallSent.set(block.id, now);
    notify("chat/toolcall", {
      token,
      callId: block.id,
      name: block.name,
      args: block.arguments ?? {},
      done,
    });
  };

  let lastAssistant: AssistantMessage | undefined;
  let responses = 0;
  let limitHit = false;

  // The limit counts model responses per send; a queued message is a new send.
  const harnessFinishTurn = session.agent.finishTurn;
  session.agent.finishTurn = async (turn, turnSignal) => {
    responses++;
    const wantsMore = turn.message.content.some((b) => b.type === "toolCall");
    if (wantsMore && responses >= run.maxIterations) {
      limitHit = true;
      await harnessFinishTurn?.(turn, turnSignal);
      return { action: "end" };
    }
    return (await harnessFinishTurn?.(turn, turnSignal)) ?? undefined;
  };

  const unsubscribe = session.subscribe((event) => {
    switch (event.type) {
      case "message_update": {
        const inner = event.assistantMessageEvent;
        if (inner.type === "text_delta") {
          endThinking();
          notify("chat/delta", { token, text: inner.delta });
        } else if (inner.type === "thinking_delta") {
          if (thinkingStart === undefined && thinkingSeconds === undefined) {
            thinkingStart = performance.now();
          }
          notify("chat/thinking", { token, text: inner.delta });
        } else if (inner.type === "toolcall_start" || inner.type === "toolcall_delta") {
          endThinking();
          sendToolcall(inner.partial, inner.contentIndex, false);
        } else if (inner.type === "toolcall_end") {
          sendToolcall(inner.partial, inner.contentIndex, true);
        }
        return;
      }
      case "message_start":
        thinkingStart = undefined;
        thinkingSeconds = undefined;
        break;
      case "message_end":
        if (event.message.role === "user") {
          responses = 0;
        } else if (event.message.role === "assistant") {
          endThinking();
          pendingThinking = thinkingSeconds;
          lastAssistant = event.message as AssistantMessage;
          markDroppedStream(lastAssistant);
        }
        break;
      case "compaction_start":
        notify("chat/compaction", { token, phase: "start", reason: event.reason });
        break;
      case "compaction_end":
        notify("chat/compaction", {
          token,
          phase: "end",
          reason: event.reason,
          aborted: event.aborted,
          ...(event.errorMessage ? { error: event.errorMessage } : {}),
        });
        break;
      case "auto_retry_start":
        heldFailure = undefined;
        notify("chat/retry", {
          token,
          phase: "start",
          attempt: event.attempt,
          maxAttempts: event.maxAttempts,
          delayMs: event.delayMs,
        });
        break;
      case "auto_retry_end":
        notify("chat/retry", {
          token,
          phase: "end",
          attempt: event.attempt,
          success: event.success,
        });
        break;
      case "queue_update":
        notify("chat/queue", { token, followUps: event.followUp.length });
        break;
      default:
        break;
    }
    queueMicrotask(flush);
  });

  // When a send has failed for good, the fallback picks up from the same transcript: the
  // failed reply leaves the model's context and nothing the user wrote is sent twice.
  const fallBackIfFailed = async () => {
    flush();
    const fallback = run.fallback;
    if (!fallback || usingFallback || !heldFailure || signal.aborted) return;
    // A fallback that isn't signed in leaves the default model's own error standing.
    if (!(await env.runtime.checkAuth(fallback.provider).catch(() => undefined))) return;
    usingFallback = true;
    const note = fallbackNote(run.model, fallback, lastAssistant?.errorMessage);
    manager.appendContextEdit((heldFailure as { id: string }).id, null);
    heldFailure = undefined;
    session.refreshContext();
    await session.setModel(capped(fallback));
    pendingNote = note;
    notify("chat/fallback", { token, providerId: fallback.provider, model: fallback.id, note });
    await session.agent.continue();
    flush();
  };

  const abort = () => void session.abort();
  signal.addEventListener("abort", abort, { once: true });

  try {
    const first = splitUserContent(run.user);
    await session.prompt(first.text, { images: first.images });
    await fallBackIfFailed();

    // A run that stopped at the limit, or a message queued as the run ended, leaves the queue
    // full with nothing to drain it.
    while (!signal.aborted && session.pendingMessageCount > 0) {
      const { steering, followUp } = session.clearQueue();
      limitHit = false;
      for (const text of [...steering, ...followUp]) {
        if (signal.aborted) break;
        await session.prompt(text);
        await fallBackIfFailed();
      }
    }

    flush();
    if (heldFailure) {
      sendEntry(heldFailure);
      if (!signal.aborted) {
        const failure = lastAssistant?.errorMessage ?? "provider error";
        throw new Error(usingFallback ? `The fallback model also failed: ${failure}` : failure);
      }
    }
    if (signal.aborted) return "aborted";
    if (limitHit) {
      notify("chat/stopped", { token, reason: TURN_LIMIT, limit: run.maxIterations });
      return TURN_LIMIT;
    }
    return lastAssistant?.stopReason ?? "stop";
  } catch (error) {
    if (signal.aborted) return "aborted";
    throw error;
  } finally {
    signal.removeEventListener("abort", abort);
    unsubscribe();
    if (liveChats.get(run.sessionId) === live) liveChats.delete(run.sessionId);
    session.dispose();
  }
}
