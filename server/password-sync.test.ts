import assert from "node:assert/strict";
import Database from "better-sqlite3";
import { test } from "node:test";

// server/password-sync.ts imports server/provision.ts, which imports
// server/inventory.ts -> server/config.ts (the instance JSON is loaded at
// import time). Point it at a self-contained temp fixture (not a tracked
// deploy/instances/*.json) so editing a real instance cannot break the suite.
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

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
  snikket: { host: "gw", domain: "chat.example.net" },
  fluxer: { host: "gw", domain: "fluxer.example.net" },
};

const dir = mkdtempSync(join(tmpdir(), "kunguru-password-sync-test-"));
const cfgPath = join(dir, "instance.json");
writeFileSync(cfgPath, JSON.stringify(BASE));
process.env.KUNGURU_CONFIG = cfgPath;
delete process.env.KUNGURU_INSTANCE;

const ps = await import("./password-sync");
const dbm = await import("./db");

test.after(() => {
  rmSync(dir, { recursive: true, force: true });
});

// --- Pure decision logic (selectPlatformsNeedingSync) ---------------------

const P = [
  { platform: "snikket" as const, stepName: "snikket-password" as const },
  { platform: "fluxer" as const, stepName: "fluxer-password" as const },
];

test("a missing marker means the platform needs a sync", () => {
  const needed = ps.selectPlatformsNeedingSync(P, {}, "hash-a");
  assert.deepEqual(needed.map((p) => p.platform), ["snikket", "fluxer"]);
});

test("a matching marker means the platform is in sync", () => {
  const needed = ps.selectPlatformsNeedingSync(
    P,
    { snikket: "hash-a", fluxer: "hash-a" },
    "hash-a",
  );
  assert.deepEqual(needed, []);
});

test("a differing marker means the platform needs a sync", () => {
  const needed = ps.selectPlatformsNeedingSync(
    P,
    { snikket: "hash-old", fluxer: "hash-a" },
    "hash-a",
  );
  assert.deepEqual(needed.map((p) => p.platform), ["snikket"]);
});

test("one platform in sync, the other missing", () => {
  const needed = ps.selectPlatformsNeedingSync(P, { snikket: "hash-a" }, "hash-a");
  assert.deepEqual(needed.map((p) => p.platform), ["fluxer"]);
});

test("a disabled platform is not in the list at all (excluded upstream)", () => {
  // platformsForUser only returns enabled platforms; selectPlatformsNeedingSync
  // never invents one.
  const needed = ps.selectPlatformsNeedingSync(
    [{ platform: "fluxer" as const, stepName: "fluxer-password" as const }],
    { fluxer: "hash-a" },
    "hash-a",
  );
  assert.deepEqual(needed, []);
});

// --- Marker table + platformsForUser / platformsNeedingSync ---------------

function freshDb(): Database.Database {
  const db = new Database(":memory:");
  db.pragma("foreign_keys = ON");
  db.exec(dbm.SCHEMA);
  db.prepare(
    "INSERT INTO hosts (name, role, ssh_target, enabled) VALUES ('gw','admin','localhost',1)",
  ).run();
  db.prepare(
    "INSERT INTO users (username, password_hash, role, kind) VALUES ('nat','hash-1','admin','user')",
  ).run();
  db.prepare(
    "INSERT INTO users (username, password_hash, role, kind) VALUES ('ops-team','hash-2','user','group')",
  ).run();
  return db;
}

test("markers round-trip (get/set/delete/list)", () => {
  const db = freshDb();
  assert.equal(dbm.getPasswordSync(db, 1, "snikket"), undefined);
  dbm.setPasswordSync(db, 1, "snikket", "hash-1");
  assert.equal(dbm.getPasswordSync(db, 1, "snikket")?.synced_hash, "hash-1");
  dbm.setPasswordSync(db, 1, "snikket", "hash-2");
  assert.equal(dbm.getPasswordSync(db, 1, "snikket")?.synced_hash, "hash-2");
  dbm.setPasswordSync(db, 1, "fluxer", "hash-1");
  assert.equal(dbm.listPasswordSync(db).length, 2);
  dbm.deletePasswordSync(db, 1, "snikket");
  assert.equal(dbm.getPasswordSync(db, 1, "snikket"), undefined);
  assert.equal(dbm.getPasswordSync(db, 1, "fluxer")?.synced_hash, "hash-1");
  dbm.deletePasswordSync(db, 1);
  assert.equal(dbm.listPasswordSync(db).length, 0);
});

test("platformsForUser: only enabled platforms the user has an identity on", () => {
  const db = freshDb();
  // A group never has external identities.
  assert.deepEqual(ps.platformsForUser(db, 2), []);
  // No accounts row, no fluxer_accounts row -> no platforms yet.
  assert.deepEqual(ps.platformsForUser(db, 1), []);

  // Provisioned account (snikket identity) only.
  db.prepare(
    "INSERT INTO accounts (user_id, host_id, status) VALUES (1, 1, 'active')",
  ).run();
  assert.deepEqual(
    ps.platformsForUser(db, 1).map((p) => p.platform),
    ["snikket"],
  );

  // Add the Fluxer mapping.
  db.prepare(
    "INSERT INTO fluxer_accounts (user_id, fluxer_user_id, fluxer_username) VALUES (1, '123', 'nat')",
  ).run();
  assert.deepEqual(
    ps.platformsForUser(db, 1).map((p) => p.platform),
    ["snikket", "fluxer"],
  );
  assert.deepEqual(
    ps.platformsForUser(db, 1).map((p) => p.stepName),
    ["snikket-password", "fluxer-password"],
  );
});

test("platformsNeedingSync: missing marker needs sync, matching marker does not", () => {
  const db = freshDb();
  db.prepare(
    "INSERT INTO accounts (user_id, host_id, status) VALUES (1, 1, 'active')",
  ).run();
  db.prepare(
    "INSERT INTO fluxer_accounts (user_id, fluxer_user_id, fluxer_username) VALUES (1, '123', 'nat')",
  ).run();
  assert.deepEqual(
    ps.platformsNeedingSync(db, 1, "hash-1").map((p) => p.platform),
    ["snikket", "fluxer"],
  );
  dbm.setPasswordSync(db, 1, "snikket", "hash-1");
  dbm.setPasswordSync(db, 1, "fluxer", "hash-1");
  assert.deepEqual(ps.platformsNeedingSync(db, 1, "hash-1"), []);
  // The password changed: both markers are now stale.
  assert.deepEqual(
    ps.platformsNeedingSync(db, 1, "hash-new").map((p) => p.platform),
    ["snikket", "fluxer"],
  );
  // markPasswordSynced records every platform the user has an identity on.
  ps.markPasswordSynced(db, 1, "hash-new");
  assert.deepEqual(ps.platformsNeedingSync(db, 1, "hash-new"), []);
  // forgetPasswordSync drops them so the next login re-pushes.
  ps.forgetPasswordSync(db, 1);
  assert.deepEqual(
    ps.platformsNeedingSync(db, 1, "hash-new").map((p) => p.platform),
    ["snikket", "fluxer"],
  );
});

test("the Fluxer has_password probe fills the gap when the marker says in sync", () => {
  const platforms = P;
  // Marker in sync -> nothing needed; has_password false -> Fluxer added back.
  assert.deepEqual(
    ps.applyFluxerProbe([], platforms, false).map((p) => p.platform),
    ["fluxer"],
  );
  // has_password true (or unknown) changes nothing.
  assert.deepEqual(ps.applyFluxerProbe([], platforms, true), []);
  assert.deepEqual(ps.applyFluxerProbe([], platforms, undefined), []);
  // Fluxer already needed -> not duplicated.
  const needed = ps.selectPlatformsNeedingSync(platforms, {}, "hash-a");
  assert.deepEqual(
    ps.applyFluxerProbe(needed, platforms, false).map((p) => p.platform),
    ["snikket", "fluxer"],
  );
  // No fluxer identity -> the probe cannot add one.
  assert.deepEqual(
    ps.applyFluxerProbe([], [platforms[0]], false).map((p) => p.platform),
    [],
  );
});
