import {
  chmodSync,
  existsSync,
  mkdirSync,
  readFileSync,
  renameSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import type {
  AuthOperationOptions,
  Credential,
  CredentialInfo,
  CredentialStore,
} from "@earendil-works/pi-ai";

/**
 * File-backed pi-ai CredentialStore:
 * Stores credentials in credentials.json with strict 0600 file permissions.
 * Writes are atomic via temporary file + renameSync and serialized across all providers
 * to eliminate clobbering races.
 */
export class FileCredentialStore implements CredentialStore {
  private chain: Promise<unknown> = Promise.resolve();

  constructor(private path: string) {
    if (existsSync(this.path)) {
      try {
        chmodSync(this.path, 0o600);
      } catch {}
    }
  }

  private load(): Record<string, Credential> {
    try {
      return JSON.parse(readFileSync(this.path, "utf8"));
    } catch {
      return {};
    }
  }

  private save(all: Record<string, Credential>): void {
    const dir = dirname(this.path);
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    try {
      chmodSync(dir, 0o700);
    } catch {}
    const tmp = `${this.path}.tmp`;
    writeFileSync(tmp, JSON.stringify(all, null, 2) + "\n", { mode: 0o600 });
    try {
      chmodSync(tmp, 0o600);
    } catch {}
    renameSync(tmp, this.path);
    try {
      chmodSync(this.path, 0o600);
    } catch {}
  }

  private enqueue<T>(task: () => Promise<T>): Promise<T> {
    const next = this.chain.then(task, task);
    this.chain = next.catch(() => {});
    return next;
  }

  async read(
    providerId: string,
    _options?: AuthOperationOptions,
  ): Promise<Credential | undefined> {
    return this.load()[providerId];
  }

  async list(
    _options?: AuthOperationOptions,
  ): Promise<readonly CredentialInfo[]> {
    return Object.entries(this.load()).map(([providerId, cred]) => ({
      providerId,
      type: cred.type,
    }));
  }

  async modify(
    providerId: string,
    fn: (current: Credential | undefined) => Promise<Credential | undefined>,
    _options?: AuthOperationOptions,
  ): Promise<Credential | undefined> {
    return this.enqueue(async () => {
      const all = this.load();
      const next = await fn(all[providerId]);
      if (next !== undefined) {
        all[providerId] = next;
        this.save(all);
      }
      return all[providerId];
    });
  }

  async delete(
    providerId: string,
    _options?: AuthOperationOptions,
  ): Promise<void> {
    await this.enqueue(async () => {
      const all = this.load();
      if (providerId in all) {
        delete all[providerId];
        this.save(all);
      }
    });
  }
}

/** Non-secret backend settings: endpoint overrides and local provider URLs. */
export interface BackendConfig {
  baseUrlOverrides: Record<string, string>;
  localProviders: Record<string, string>;
}

export class ConfigStore {
  private config: BackendConfig;

  constructor(private path: string) {
    let loaded: Partial<BackendConfig> = {};
    try {
      loaded = JSON.parse(readFileSync(path, "utf8"));
    } catch {
      // First run or missing file
    }
    this.config = {
      baseUrlOverrides: loaded.baseUrlOverrides ?? {},
      localProviders: loaded.localProviders ?? {},
    };
  }

  get(): BackendConfig {
    return this.config;
  }

  update(fn: (config: BackendConfig) => void): void {
    fn(this.config);
    mkdirSync(dirname(this.path), { recursive: true });
    const tmp = `${this.path}.tmp`;
    writeFileSync(tmp, JSON.stringify(this.config, null, 2) + "\n");
    renameSync(tmp, this.path);
  }
}

export function dataPaths(dataDir: string): {
  credentials: string;
  settings: string;
  models: string;
} {
  return {
    credentials: join(dataDir, "credentials.json"),
    settings: join(dataDir, "settings.json"),
    models: join(dataDir, "models.json"),
  };
}

/**
 * Ensures legacy auth.json / config.json are seamlessly migrated to credentials.json / settings.json.
 */
export function migrateLegacyLayout(dataDir: string): void {
  const moves: ReadonlyArray<readonly [string, string]> = [
    [join(dataDir, "auth.json"), join(dataDir, "credentials.json")],
    [join(dataDir, "config.json"), join(dataDir, "settings.json")],
  ];
  for (const [from, to] of moves) {
    if (!existsSync(from) || existsSync(to)) continue;
    try {
      renameSync(from, to);
    } catch {
      // Keep old copy if rename fails
    }
  }
}
