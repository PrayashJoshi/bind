/**
 * Builds pi's AgentSession with every boundary passed explicitly. This file is the definition of
 * containment: the model gets only Bind's tools, and nothing is discovered from disk apart from
 * the one skills folder Bind owns.
 *
 * A contained session is still an ordinary process with the user's file rights. An OS-level
 * sandbox arrives with signing, post-MVP.
 */
import type { Api, Model } from "@earendil-works/pi-ai";
import type { ThinkingLevel } from "@earendil-works/pi-agent-core";
import {
  type AgentSession,
  createAgentSession,
  createExtensionRuntime,
  loadSkillsFromDir,
  type ModelRuntime,
  type ResourceLoader,
  type SessionManager,
  SettingsManager,
  type ToolDefinition,
} from "@earendil-works/pi-coding-agent";

/**
 * Hands pi exactly the prompt and skills of one send. pi's default loader walks parent folders
 * for AGENTS.md and CLAUDE.md and scans ~/.pi and ~/.agents; this one cannot.
 */
function containedResources(
  systemPrompt: string,
  skillsDir: string,
): ResourceLoader {
  const skills = loadSkillsFromDir({ dir: skillsDir, source: "bind" });
  return {
    getExtensions: () => ({
      extensions: [],
      errors: [],
      runtime: createExtensionRuntime(),
    }),
    getSkills: () => skills,
    getPrompts: () => ({ prompts: [], diagnostics: [] }),
    getThemes: () => ({ themes: [], diagnostics: [] }),
    getAgentsFiles: () => ({ agentsFiles: [] }),
    getSystemPrompt: () => systemPrompt,
    getSystemPromptSource: () => undefined,
    getAppendSystemPrompt: () => [],
    getAppendSystemPromptSources: () => [],
    extendResources: () => {},
    reload: async () => {},
  };
}

export interface ContainedSessionOptions {
  /** Bind's private agent folder. pi writes nothing there today; it must not be the user's. */
  harnessDir: string;
  skillsDir: string;
  runtime: ModelRuntime;
  model: Model<Api>;
  thinkingLevel: ThinkingLevel;
  systemPrompt: string;
  tools: ToolDefinition[];
  sessionManager: SessionManager;
  /** Retries of a failed reply. Unset keeps pi's default. */
  retryLimit?: number;
}

export async function createContainedSession(
  options: ContainedSessionOptions,
): Promise<AgentSession> {
  const { session } = await createAgentSession({
    // The prompt's <cwd> section names this folder, and skills resolve relative paths in it.
    cwd: options.skillsDir,
    agentDir: options.harnessDir,
    modelRuntime: options.runtime,
    model: options.model,
    thinkingLevel: options.thinkingLevel,
    // An allowlist, not noTools: that switch would hide Bind's tools as well.
    tools: options.tools.map((tool) => tool.name),
    customTools: options.tools,
    resourceLoader: containedResources(options.systemPrompt, options.skillsDir),
    sessionManager: options.sessionManager,
    settingsManager: SettingsManager.inMemory({
      compaction: { enabled: true },
      retry: {
        enabled: true,
        ...(options.retryLimit !== undefined ? { maxRetries: options.retryLimit } : {}),
      },
      cacheWarming: "off",
      defaultProjectTrust: "never",
      enableInstallTelemetry: false,
      enableAnalytics: false,
    }),
  });
  return session;
}
