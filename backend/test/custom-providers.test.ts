import { describe, expect, test } from "bun:test";
import {
  addCustomProvider,
  removeCustomProvider,
  slugifyProviderId,
} from "../src/custom-providers.ts";

const gateway = {
  name: "Gateway",
  baseUrl: "https://x.test/v1",
  models: ["model-a", "model-b"],
};

describe("slugifyProviderId", () => {
  test("lowercases and joins words with hyphens", () => {
    expect(slugifyProviderId("Team Gateway")).toBe("team-gateway");
    expect(slugifyProviderId("  My  Provider!! ")).toBe("my-provider");
  });
});

describe("addCustomProvider", () => {
  test("creates models.json when there is none", () => {
    const root = JSON.parse(addCustomProvider(undefined, "gateway", gateway));
    expect(root.providers.gateway).toEqual({
      name: "Gateway",
      baseUrl: "https://x.test/v1",
      api: "openai-completions",
      models: [
        { id: "model-a", name: "model-a" },
        { id: "model-b", name: "model-b" },
      ],
    });
  });

  test("keeps other providers and top-level keys", () => {
    const existing = JSON.stringify({
      $schema: "https://example.test/schema.json",
      providers: { other: { baseUrl: "http://x", models: [{ id: "m" }] } },
    });
    const root = JSON.parse(addCustomProvider(existing, "gateway", gateway));
    expect(root.$schema).toBe("https://example.test/schema.json");
    expect(Object.keys(root.providers).sort()).toEqual(["gateway", "other"]);
  });

  test("refuses an id that is already in the file, so nothing is replaced", () => {
    const first = addCustomProvider(undefined, "gateway", gateway);
    expect(() => addCustomProvider(first, "gateway", { ...gateway, models: ["m"] })).toThrow(
      'A provider called "gateway" already exists',
    );
  });

  test("refuses a taken id even when that entry is broken", () => {
    const broken = JSON.stringify({ providers: { gateway: { models: "not-a-list" } } });
    expect(() => addCustomProvider(broken, "gateway", gateway)).toThrow("already exists");
  });

  test("never writes a key into models.json", () => {
    expect(addCustomProvider(undefined, "gateway", gateway)).not.toContain("apiKey");
  });

  test("refuses a file that is not a JSON object, and says so in plain words", () => {
    expect(() => addCustomProvider("[1, 2]", "gateway", gateway)).toThrow(
      "models.json must contain a JSON object",
    );
    expect(() => addCustomProvider("{not json", "gateway", gateway)).toThrow(
      "models.json is not valid JSON",
    );
  });
});

describe("removeCustomProvider", () => {
  test("removes only the named provider", () => {
    const both = addCustomProvider(
      addCustomProvider(undefined, "gateway", gateway),
      "gateway-backup",
      { ...gateway, name: "Gateway Backup" },
    );
    const root = JSON.parse(removeCustomProvider(both, "gateway"));
    expect(Object.keys(root.providers)).toEqual(["gateway-backup"]);
  });

  test("is a no-op for an unknown id", () => {
    const root = JSON.parse(removeCustomProvider(undefined, "missing"));
    expect(root).toEqual({ providers: {} });
  });
});
