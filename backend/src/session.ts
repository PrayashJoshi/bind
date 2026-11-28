/**
 * Chat transcripts: pi's v3 session JSONL, one file per conversation at <chatsDir>/<id>.jsonl.
 * The sidecar is the sole writer, through pi's SessionManager. Swift reads the files and the
 * chat/entry notifications.
 */
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  CURRENT_SESSION_VERSION,
  SessionManager,
} from "@earendil-works/pi-coding-agent";

/** The custom entry type Bind writes for shell display metadata. */
export const DISPLAY_ENTRY = "bind.display";

/**
 * Open <dir>/<id>.jsonl through pi's manager. A new chat gets its header written first, so
 * the file exists from the first send; pi would otherwise wait for the first reply.
 */
export function openChatSession(
  dir: string,
  id: string,
  cwd: string,
): SessionManager {
  if (!/^[A-Za-z0-9_-]+$/.test(id)) {
    throw new Error(`invalid session id: ${id}`);
  }
  const path = join(dir, `${id}.jsonl`);
  if (!existsSync(path)) {
    mkdirSync(dir, { recursive: true });
    writeFileSync(
      path,
      JSON.stringify({
        type: "session",
        version: CURRENT_SESSION_VERSION,
        id,
        timestamp: new Date().toISOString(),
        cwd: "",
      }) + "\n",
    );
  }
  return SessionManager.open(path, dir, cwd);
}

/** Record a changed model or thinking level, as the shell's picker can change them per send. */
export function noteSettings(
  session: SessionManager,
  provider: string,
  modelId: string,
  thinkingLevel: string,
): void {
  const now = session.buildSessionContext();
  if (now.model?.provider !== provider || now.model?.modelId !== modelId) {
    session.appendModelChange(provider, modelId);
  }
  if (
    now.thinkingLevel !== thinkingLevel ||
    !session.getBranch().some((e) => e.type === "thinking_level_change")
  ) {
    session.appendThinkingLevelChange(thinkingLevel);
  }
}
