import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

// server/sites.ts pulls in server/inventory.ts -> server/config.ts, which loads
// the instance JSON at import time. Point it at a self-contained temp fixture
// (not a tracked deploy/instances/*.json) so editing a real instance cannot
// break the suite, then import the pure validation functions.
const BASE: Record<string, unknown> = {
  domain: "example.net",
  cookieDomain: "users.example.net",
  acmeEmail: "admin@example.net",
  sitesCert: "example-sites",
  gatewayWgIp: "10.0.0.1",
  gatewayHost: "gw",
  sshUser: "kunguru",
  llm: {
    apiUrl: "http://127.0.0.1:40114",
    baseUrl: "https://llm.example.net/v1",
    providers: ["local"],
    model: "default-model",
    reasoningEffort: "low",
    keysFile: "/etc/olla/keys.yaml",
    keyPolicy: { maxConcurrent: 16, requestsPerMinute: 600, tokensPerDay: 0 },
  },
  hosts: [
    { name: "gw", role: "admin", sshTarget: "localhost" },
    { name: "host2", role: "user-server", sshTarget: "10.0.0.2" },
  ],
  runtime: { port: 3030, host: "127.0.0.1" },
};

const dir = mkdtempSync(join(tmpdir(), "kunguru-usernames-test-"));
const cfgPath = join(dir, "instance.json");
writeFileSync(cfgPath, JSON.stringify(BASE));
process.env.KUNGURU_CONFIG = cfgPath;
delete process.env.KUNGURU_INSTANCE;

const {
  isProvisionableGroupName,
  isProvisionableSiteLabel,
  isProvisionableUsername,
} = await import("./sites");

test.after(() => {
  rmSync(dir, { recursive: true, force: true });
});

test("individual usernames are Fluxer-compatible (letters/digits only)", () => {
  for (const ok of ["nat", "kunguru", "nerdscripts", "a", "a1b2", "z".repeat(32)]) {
    assert.equal(isProvisionableUsername(ok), true, `expected valid: ${ok}`);
  }
  for (const bad of [
    "a-b",
    "ndinda-operations",
    "jeff-dev",
    "ab_",
    "-a",
    "",
    "1abc",
    "UPPER",
    "z".repeat(33),
    "chat", // reserved
    "users", // reserved
  ]) {
    assert.equal(isProvisionableUsername(bad), false, `expected invalid: ${bad}`);
  }
});

test("groups and static-site labels keep the hyphen-allowing rule", () => {
  for (const ok of ["ndinda-operations", "agent-test-group", "ops", "my-site"]) {
    assert.equal(isProvisionableGroupName(ok), true, `expected group valid: ${ok}`);
    assert.equal(isProvisionableSiteLabel(ok), true, `expected site valid: ${ok}`);
  }
  assert.equal(isProvisionableGroupName("ops-dev"), false); // reserved suffix
  assert.equal(isProvisionableGroupName("chat"), false); // reserved
});

test("group names allow 32 chars and reject a leading hyphen", () => {
  // 32 chars with hyphens: valid (the label rule caps at 32 total).
  assert.equal(
    isProvisionableGroupName("a" + "-b".repeat(15) + "c"), // 32 chars
    true,
  );
  // 33 chars: invalid.
  assert.equal(isProvisionableGroupName("a" + "-b".repeat(16)), false);
  // A leading hyphen is not a DNS label: invalid.
  assert.equal(isProvisionableGroupName("-leading"), false);
  assert.equal(isProvisionableSiteLabel("-leading"), false);
});
