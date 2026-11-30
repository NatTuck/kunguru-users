import assert from "node:assert/strict";
import { test } from "node:test";
import {
  hashKey,
  mintKeyToken,
  parseOllaModels,
  renderKeyEntry,
} from "./llm-keys";

test("hashKey is the lowercase sha256 of the token", () => {
  assert.equal(
    hashKey("abc"),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  );
});

test("mintKeyToken is fresh per call", () => {
  const a = mintKeyToken();
  const b = mintKeyToken();
  assert.notEqual(a, b);
  assert.ok(a.length >= 43);
});

test("renderKeyEntry emits the managed marker and policy", () => {
  const text = renderKeyEntry({
    name: "alice",
    hash: "a".repeat(64),
    allowedModels: ["*"],
    allowedProviders: ["raven"],
    maxConcurrent: 16,
    requestsPerMinute: 600,
    tokensPerDay: 0,
  });
  assert.match(text, /^ {2}- name: "alice"$/m);
  assert.match(text, /key_sha256: a{64}/);
  assert.match(text, /allowed_providers: \["raven"\]/);
  assert.match(text, /max_concurrent: 16/);
  assert.match(text, /note: "kunguru-users"/);
  assert.ok(text.endsWith("\n"));
});

test("parseOllaModels maps ids and endpoint names", () => {
  const body = {
    object: "list",
    data: [
      {
        id: "realderpz/Swift-1.5-Qwen3.8-27B-FP8",
        olla: { availability: [{ endpoint: "raven", state: "unknown" }] },
      },
      { id: "qwen3.8-flash", olla: { availability: [{ endpoint: "raven" }] } },
      { id: "qwen3.8-flash", olla: { availability: [{ endpoint: "other" }] } },
      { id: "", olla: {} },
      { olla: {} },
      null,
    ],
  };
  assert.deepEqual(parseOllaModels(body), [
    { id: "realderpz/Swift-1.5-Qwen3.8-27B-FP8", provider: "raven" },
    { id: "qwen3.8-flash", provider: "raven" },
  ]);
});

test("parseOllaModels tolerates junk", () => {
  assert.deepEqual(parseOllaModels(null), []);
  assert.deepEqual(parseOllaModels({ data: "nope" }), []);
  assert.deepEqual(parseOllaModels({ data: [{ id: "m" }] }), [
    { id: "m", provider: "" },
  ]);
});
