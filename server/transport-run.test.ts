import assert from "node:assert/strict";
import { test } from "node:test";
import { buildRemotePayload } from "./transport/run";

// The provisioning transport feeds env exports + an optional prelude library
// (scripts/lib/git-checkout.sh for the hermes/webui steps) + the script to
// `sudo bash -s` on stdin, in that order.

test("buildRemotePayload puts env first, then the prelude, then the script", () => {
  const payload = buildRemotePayload({
    env: { USERNAME: "alice" },
    prelude: "# lib\ngit_checkout_converge() { :; }\n",
    script: "set -euo pipefail\ngit_checkout_converge a b c\n",
  });
  const envAt = payload.indexOf("export USERNAME='alice'");
  const preludeAt = payload.indexOf("git_checkout_converge()");
  const scriptAt = payload.indexOf("set -euo pipefail");
  assert.ok(envAt >= 0, "env export present");
  assert.ok(preludeAt >= 0, "prelude present");
  assert.ok(scriptAt >= 0, "script present");
  assert.ok(envAt < preludeAt && preludeAt < scriptAt, "order is env, prelude, script");
});

test("buildRemotePayload omits the prelude when not given", () => {
  const payload = buildRemotePayload({ script: "echo hi\n" });
  assert.equal(payload, "echo hi\n");
});

test("buildRemotePayload single-quotes env values with embedded quotes", () => {
  const payload = buildRemotePayload({
    env: { X: "it's" },
    script: "echo ok",
  });
  assert.ok(payload.startsWith("export X='it'\\''s'"));
});

test("buildRemotePayload keeps a newline separator after a prelude without a trailing newline", () => {
  const payload = buildRemotePayload({
    prelude: "foo() { :; }",
    script: "foo\n",
  });
  assert.equal(payload, "foo() { :; }\nfoo\n");
});

test("buildRemotePayload does not add a second newline after a prelude that has one", () => {
  const payload = buildRemotePayload({
    prelude: "foo() { :; }\n",
    script: "foo\n",
  });
  assert.equal(payload, "foo() { :; }\nfoo\n");
});

test("buildRemotePayload separates env lines from the script", () => {
  const payload = buildRemotePayload({
    env: { A: "1", B: "2" },
    script: "echo hi\n",
  });
  assert.equal(payload, "export A='1'\nexport B='2'\necho hi\n");
});
