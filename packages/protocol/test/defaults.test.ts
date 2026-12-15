import { expect, test } from "bun:test";
import {
  isChatProvider,
  isManagedProvider,
  preferredProviderSelection,
  RUNTIME_DEFAULTS,
  runtimeDefaults,
} from "../src/index";

test("top-level kite.defaults.json sets Neon XHigh subtask and Codex 6.2 max defaults", () => {
  expect(RUNTIME_DEFAULTS).toEqual({
    subtask: {
      provider: "antigravity",
      model: "gemini-4-neon",
      effort: "xhigh",
    },
    providers: {
      antigravity: {
        model: "gemini-4-neon",
        effort: "xhigh",
      },
      codex: {
        model: "gpt-6.2-sol",
        effort: "max",
      },
    },
  });
  expect(preferredProviderSelection("antigravity", true)).toEqual({
    model: "gemini-4-neon",
    effort: "xhigh",
  });
  expect(preferredProviderSelection("codex", true)).toEqual({
    model: "gpt-6.2-sol",
    effort: "max",
  });
  expect(preferredProviderSelection("codex", false)).toEqual({
    model: "gpt-6.2-sol",
    effort: "max",
  });
  expect(preferredProviderSelection("ply", true)).toBeUndefined();
  expect(preferredProviderSelection("pi", true)).toBeUndefined();
  expect(isManagedProvider("pi")).toBe(true);
  expect(isChatProvider("pi")).toBe(true);
});

test("runtimeDefaults validates provider names and rejects unknown fields", () => {
  expect(
    runtimeDefaults({
      subtask: { provider: "pi", model: "google-ai-ultra/gemini-4-neon", effort: "high" },
      providers: { pi: { model: "openai/gpt-6.3-astra", effort: "xhigh" } },
    }),
  ).toEqual({
    subtask: { provider: "pi", model: "google-ai-ultra/gemini-4-neon", effort: "high" },
    providers: { pi: { model: "openai/gpt-6.3-astra", effort: "xhigh" } },
  });
  expect(() =>
    runtimeDefaults({
      subtask: { provider: "unknown", model: "x" },
    }),
  ).toThrow("invalid subtask default provider");
  expect(() =>
    runtimeDefaults({
      subtask: { provider: "antigravity", model: "gemini-4-neon", extra: true },
    }),
  ).toThrow("unknown subtask default field");
  expect(() =>
    runtimeDefaults({
      subtask: { provider: "antigravity", model: "gemini-4-neon" },
      providers: { claude: { model: "claude-sonnet" } },
    }),
  ).toThrow("invalid runtime default provider");
});
