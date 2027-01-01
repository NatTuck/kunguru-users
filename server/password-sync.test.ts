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

test("platformsForUser: a group with an accounts row still has no platforms", () => {
  const db = freshDb();
  // User 2 is the group; give it an accounts row (provisionGroup does).
  db.prepare(
    "INSERT INTO accounts (user_id, host_id, status) VALUES (2, 1, 'active')",
  ).run();
  assert.deepEqual(ps.platformsForUser(db, 2), []);
  // Even a stray fluxer mapping on a group is ignored.
  db.prepare(
    "INSERT INTO fluxer_accounts (user_id, fluxer_user_id, fluxer_username) VALUES (2, '999', 'ops-team')",
  ).run();
  assert.deepEqual(ps.platformsForUser(db, 2), []);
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
  // Writing the current hash to both markers puts them back in sync.
  dbm.setPasswordSync(db, 1, "snikket", "hash-new");
  dbm.setPasswordSync(db, 1, "fluxer", "hash-new");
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

test("the Fluxer probe is throttled to once per interval", () => {
  const now = Date.parse("2027-01-01T12:00:00Z");
  const hourAgo = "2027-01-01 11:00:00";
  const twoDaysAgo = "2026-12-30 12:00:00";
  // No marker -> probe.
  assert.equal(
    ps.shouldProbeFluxer({
      fluxerMapped: true,
      alreadyNeeded: false,
      markerSyncedAt: null,
      now,
    }),
    true,
  );
  // Marker written an hour ago -> too soon, skip the probe.
  assert.equal(
    ps.shouldProbeFluxer({
      fluxerMapped: true,
      alreadyNeeded: false,
      markerSyncedAt: hourAgo,
      now,
    }),
    false,
  );
  // Marker older than the interval -> probe.
  assert.equal(
    ps.shouldProbeFluxer({
      fluxerMapped: true,
      alreadyNeeded: false,
      markerSyncedAt: twoDaysAgo,
      now,
    }),
    true,
  );
  // Not mapped / already syncing -> never probe.
  assert.equal(
    ps.shouldProbeFluxer({
      fluxerMapped: false,
      alreadyNeeded: false,
      markerSyncedAt: null,
      now,
    }),
    false,
  );
  assert.equal(
    ps.shouldProbeFluxer({
      fluxerMapped: true,
      alreadyNeeded: true,
      markerSyncedAt: null,
      now,
    }),
    false,
  );
  // An unparseable timestamp is treated as missing -> probe.
  assert.equal(
    ps.shouldProbeFluxer({
      fluxerMapped: true,
      alreadyNeeded: false,
      markerSyncedAt: "garbage",
      now,
    }),
    true,
  );
});

test("parseSqliteUtc reads sqlite datetime('now') as UTC", () => {
  assert.equal(
    ps.parseSqliteUtc("2027-01-01 12:00:00"),
    Date.parse("2027-01-01T12:00:00Z"),
  );
  assert.ok(Number.isNaN(ps.parseSqliteUtc(null)));
  assert.ok(Number.isNaN(ps.parseSqliteUtc("not a date")));
});

// --- Fluxer admin lookups against a stubbed fetch -------------------------
//
// fluxerGetUserById reads `GET /admin/users/:id`, which answers `{ users: [...] }`
// (an empty array for an unknown id). fluxerAccountHasPassword uses it to read
// has_password. Stub global fetch so no live Fluxer is needed.

interface StubCall {
  url: string;
  method: string;
}

async function withFetchStub<T>(
  handler: (call: StubCall) => { status: number; body: unknown },
  fn: () => Promise<T>,
): Promise<T> {
  const original = globalThis.fetch;
  const calls: StubCall[] = [];
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    const method = init?.method ?? "GET";
    calls.push({ url, method });
    const { status, body } = handler({ url, method });
    const text = typeof body === "string" ? body : JSON.stringify(body);
    return new Response(text, {
      status,
      headers: { "content-type": "application/json" },
    });
  }) as typeof fetch;
  try {
    return await fn();
  } finally {
    globalThis.fetch = original;
  }
}

test("fluxerGetUserById reads the {users:[...]} response shape", async () => {
  process.env.FLUXER_API_KEY = "fa_test";
  const fluxer = await import("./fluxer");
  const seen: StubCall[] = [];
  const got = await withFetchStub(
    (call) => {
      seen.push(call);
      return {
        status: 200,
        body: { users: [{ id: "42", username: "nat", has_password: false }] },
      };
    },
    () => fluxer.fluxerGetUserById("42"),
  );
  assert.equal(seen.length, 1);
  assert.match(seen[0].url, /\/admin\/users\/42$/);
  assert.deepEqual(got, {
    id: "42",
    username: "nat",
    acls: undefined,
    pendingDeletion: false,
    hasPassword: false,
  });
});

test("fluxerGetUserById returns null for an empty list and for 404", async () => {
  process.env.FLUXER_API_KEY = "fa_test";
  const fluxer = await import("./fluxer");
  const empty = await withFetchStub(
    () => ({ status: 200, body: { users: [] } }),
    () => fluxer.fluxerGetUserById("999"),
  );
  assert.equal(empty, null);
  const notFound = await withFetchStub(
    () => ({ status: 404, body: { error: "not found" } }),
    () => fluxer.fluxerGetUserById("999"),
  );
  assert.equal(notFound, null);
});

test("fluxerGetUserById rethrows non-404 failures", async () => {
  process.env.FLUXER_API_KEY = "fa_test";
  const fluxer = await import("./fluxer");
  await assert.rejects(
    withFetchStub(
      () => ({ status: 429, body: { error: "rate limited" } }),
      () => fluxer.fluxerGetUserById("42"),
    ),
    /429/,
  );
});

test("fluxerAccountHasPassword reads has_password from the mapped account", async () => {
  process.env.FLUXER_API_KEY = "fa_test";
  const db = freshDb();
  db.prepare(
    "INSERT INTO fluxer_accounts (user_id, fluxer_user_id, fluxer_username) VALUES (1, '42', 'nat')",
  ).run();
  const noPassword = await withFetchStub(
    () => ({ status: 200, body: { users: [{ id: "42", username: "nat", has_password: false }] } }),
    () => ps.fluxerAccountHasPassword(db, 1),
  );
  assert.equal(noPassword, false);
  const withPassword = await withFetchStub(
    () => ({ status: 200, body: { users: [{ id: "42", username: "nat", has_password: true }] } }),
    () => ps.fluxerAccountHasPassword(db, 1),
  );
  assert.equal(withPassword, true);
  // An unmapped user needs no API call.
  assert.equal(await ps.fluxerAccountHasPassword(db, 2), undefined);
  // A failing probe is swallowed (undefined), never thrown.
  const failed = await withFetchStub(
    () => ({ status: 500, body: { error: "boom" } }),
    () => ps.fluxerAccountHasPassword(db, 1),
  );
  assert.equal(failed, undefined);
});

// --- syncPasswordForUser with stubbed deps ---------------------------------

function readyDb(): Database.Database {
  const db = freshDb();
  db.prepare(
    "INSERT INTO accounts (user_id, host_id, status) VALUES (1, 1, 'active')",
  ).run();
  db.prepare(
    "INSERT INTO fluxer_accounts (user_id, fluxer_user_id, fluxer_username) VALUES (1, '42', 'nat')",
  ).run();
  return db;
}

test("syncPasswordForUser pushes only the stale platforms and records markers", async () => {
  const db = readyDb();
  const pushed: { onlyPlatforms: string[]; passwordHash: string }[] = [];
  // Snikket is in sync; Fluxer has no marker -> only fluxer is pushed.
  dbm.setPasswordSync(db, 1, "snikket", "hash-1");
  const res = await ps.syncPasswordForUser(
    db,
    { id: 1, username: "nat" },
    "pw",
    "hash-1",
    {
      probe: async () => true,
      push: async (o) => {
        pushed.push({ onlyPlatforms: o.onlyPlatforms, passwordHash: o.passwordHash });
        return { jobId: 7, status: "succeeded" };
      },
    },
  );
  assert.deepEqual(pushed, [{ onlyPlatforms: ["fluxer"], passwordHash: "hash-1" }]);
  assert.deepEqual(res, { synced: ["fluxer"], failed: [], skipped: false });
});

test("syncPasswordForUser skips when everything is in sync (no push)", async () => {
  const db = readyDb();
  dbm.setPasswordSync(db, 1, "snikket", "hash-1");
  dbm.setPasswordSync(db, 1, "fluxer", "hash-1");
  let pushed = false;
  const res = await ps.syncPasswordForUser(
    db,
    { id: 1, username: "nat" },
    "pw",
    "hash-1",
    {
      // A fresh marker means the probe is throttled out.
      probe: async () => {
        throw new Error("probe should not run for a fresh marker");
      },
      push: async () => {
        pushed = true;
        return { jobId: 1, status: "succeeded" };
      },
    },
  );
  assert.equal(pushed, false);
  assert.equal(res.skipped, true);
});

test("syncPasswordForUser: the probe adds Fluxer when has_password is false", async () => {
  const db = readyDb();
  dbm.setPasswordSync(db, 1, "snikket", "hash-1");
  dbm.setPasswordSync(db, 1, "fluxer", "hash-1");
  // Age the Fluxer marker so the probe throttle allows the probe.
  db.prepare(
    "UPDATE password_sync SET synced_at = '2020-01-01 00:00:00' WHERE user_id = 1 AND platform = 'fluxer'",
  ).run();
  const pushed: string[][] = [];
  const res = await ps.syncPasswordForUser(
    db,
    { id: 1, username: "nat" },
    "pw",
    "hash-1",
    {
      probe: async () => false,
      push: async (o) => {
        pushed.push(o.onlyPlatforms);
        return { jobId: 2, status: "succeeded" };
      },
    },
  );
  assert.deepEqual(pushed, [["fluxer"]]);
  assert.deepEqual(res.synced, ["fluxer"]);
});

test("syncPasswordForUser reports a partial failure per platform", async () => {
  const db = readyDb();
  const res = await ps.syncPasswordForUser(
    db,
    { id: 1, username: "nat" },
    "pw",
    "hash-1",
    {
      probe: async () => true,
      push: async () => ({ jobId: 3, status: "failed", failedStep: "fluxer-password" }),
    },
  );
  // The job failed: fluxer is named as the failed platform and nothing is
  // reported as synced (we cannot tell which steps completed from here).
  assert.deepEqual(res.failed, ["fluxer"]);
  assert.deepEqual(res.synced, []);
  assert.match(res.error ?? "", /fluxer-password/);
});

test("syncPasswordForUser: a second concurrent call for the same user is skipped", async () => {
  const db = readyDb();
  let release: () => void = () => {};
  const gate = new Promise<void>((r) => {
    release = r;
  });
  let pushes = 0;
  const deps = {
    probe: async () => true,
    push: async () => {
      pushes += 1;
      await gate;
      return { jobId: 4, status: "succeeded" };
    },
  };
  const first = ps.syncPasswordForUser(db, { id: 1, username: "nat" }, "pw", "hash-1", deps);
  // The second call arrives while the first is still in flight.
  const second = await ps.syncPasswordForUser(
    db,
    { id: 1, username: "nat" },
    "pw",
    "hash-1",
    deps,
  );
  assert.equal(second.skipped, true);
  release();
  const firstResult = await first;
  assert.equal(firstResult.skipped, false);
  assert.equal(pushes, 1);
});
