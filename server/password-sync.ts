// Lazy external-password sync, generalized.
//
// A kunguru user's password is shared with their messaging identities (Snikket
// / XMPP and Fluxer). Explicit changes already push it synchronously (self
// service /auth/password, admin reset-password, enable). This module covers the
// gap where an external identity exists but its password was never pushed (or
// went stale) — e.g. accounts created by a fleet repair or by
// `fluxer-reconcile --apply`, whose external account has no password yet, or an
// identity that was created after the user's password was set.
//
// The source of truth is the app's password hash (users.password_hash). The
// `password_sync` table records, per (user, platform), the app password hash
// (users.password_hash, argon2) last pushed to that platform. A missing row, or
// a hash that differs from the current users.password_hash, means that platform
// needs a push.
//
// Push happens lazily on login (server/auth.ts), awaited with a short timeout
// and never failing the login; explicit flows still push synchronously and
// write the markers themselves. `pnpm password-sync` reports the state (and
// `--forget` drops markers so the next login re-pushes).
//
// This module is also a CLI entry point (see the bottom); `pnpm password-sync`.

import { fileURLToPath } from "node:url";
import {
  deletePasswordSync,
  getDb,
  getFluxerAccount,
  getPasswordSync,
  getAccountForUser,
  getUserById,
  listPasswordSync,
  type User,
  type SyncPlatform,
} from "./db";
import { FLUXER_DOMAIN, XMPP_DOMAIN } from "./llm";
import { fluxerGetUserById } from "./fluxer";
import { syncPlatformPasswords } from "./provision";

export interface PlatformSyncDef {
  platform: SyncPlatform;
  /** The password-sync profile step that pushes this platform's password. */
  stepName: "snikket-password" | "fluxer-password";
}

/**
 * The external platforms a user has an identity on, and the step that syncs
 * each. A platform is included only when it is enabled in the instance config
 * AND the user actually has an identity there:
 *   - snikket: the user has a provisioned `accounts` row (a Snikket account is
 *     created for every provisioned tenant while XMPP is on). Note that
 *     getAccountForUser matches pending/failed accounts too — intentional: a
 *     login of a half-provisioned user still runs the snikket step, which is
 *     idempotent and only sets the password.
 *   - fluxer: the user has a `fluxer_accounts` mapping (one Fluxer account per
 *     individual kunguru user)
 * Only individual users (`users.kind = 'user'`) are considered: groups have
 * `accounts` rows (provisionGroup) but never get external accounts.
 */
export function platformsForUser(
  db: ReturnType<typeof getDb>,
  userId: number,
): PlatformSyncDef[] {
  const row = getUserById(db, userId);
  if (!row || row.kind !== "user") return [];
  const out: PlatformSyncDef[] = [];
  if (XMPP_DOMAIN && getAccountForUser(db, userId)) {
    out.push({ platform: "snikket", stepName: "snikket-password" });
  }
  if (FLUXER_DOMAIN && getFluxerAccount(db, userId)) {
    out.push({ platform: "fluxer", stepName: "fluxer-password" });
  }
  return out;
}

/**
 * Pure decision: which of `platforms` need their password pushed, given the
 * marker rows and the user's current password hash. A platform needs a push
 * when it has no marker yet or its marker's hash differs from the current
 * password hash (the password changed since the last push).
 */
export function selectPlatformsNeedingSync<
  P extends { platform: SyncPlatform },
>(
  platforms: P[],
  markers: Partial<Record<SyncPlatform, string>>,
  currentPasswordHash: string,
): P[] {
  return platforms.filter((p) => markers[p.platform] !== currentPasswordHash);
}

/**
 * The platforms for a user that need their password pushed now. Combines
 * platformsForUser with the password_sync markers.
 */
export function platformsNeedingSync(
  db: ReturnType<typeof getDb>,
  userId: number,
  currentPasswordHash: string,
): PlatformSyncDef[] {
  const platforms = platformsForUser(db, userId);
  const markers: Partial<Record<SyncPlatform, string>> = {};
  for (const p of platforms) {
    const row = getPasswordSync(db, userId, p.platform);
    if (row) markers[p.platform] = row.synced_hash;
  }
  return selectPlatformsNeedingSync(platforms, markers, currentPasswordHash);
}

/** How often the Fluxer `has_password` probe may run per user (login path). */
export const FLUXER_PROBE_INTERVAL_MS = 24 * 60 * 60 * 1000;

/**
 * Parse a sqlite `datetime('now')` TEXT value ("YYYY-MM-DD HH:MM:SS", UTC) to
 * epoch milliseconds; NaN when unparseable. `new Date("YYYY-MM-DD HH:MM:SS")`
 * is implementation-defined (local time in some engines), so build it as UTC
 * explicitly.
 */
export function parseSqliteUtc(text: string | null | undefined): number {
  if (!text) return NaN;
  const m = /^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})/.exec(text);
  if (!m) return NaN;
  return Date.parse(`${m[1]}T${m[2]}Z`);
}

/**
 * Pure decision: should the Fluxer `has_password` probe run on this login?
 * Fluxer writes an admin audit entry for every admin read (a 200/min lookup
 * bucket), so the probe is throttled rather than run on every login: it runs
 * only when the marker is missing, or when the marker was written more than
 * FLUXER_PROBE_INTERVAL_MS ago. It never runs when Fluxer is already going to
 * be synced (the marker mismatch already put it in the list).
 */
export function shouldProbeFluxer(opts: {
  fluxerMapped: boolean;
  alreadyNeeded: boolean;
  markerSyncedAt: string | null | undefined;
  now?: number;
}): boolean {
  if (!opts.fluxerMapped || opts.alreadyNeeded) return false;
  const syncedAt = parseSqliteUtc(opts.markerSyncedAt);
  if (!Number.isFinite(syncedAt)) return true;
  const now = opts.now ?? Date.now();
  return now - syncedAt >= FLUXER_PROBE_INTERVAL_MS;
}

/**
 * Apply the Fluxer `has_password` probe to a computed "needs sync" list.
 * Pure decision (so it is testable): when the marker says Fluxer is in sync but
 * the account has no password set (has_password === false) — e.g. an account
 * created by a repair or by `fluxer-reconcile --apply` before the marker
 * existed — Fluxer is added back to the list so the login fills the gap.
 * `undefined` (probe failed / platform disabled) changes nothing.
 */
export function applyFluxerProbe<P extends { platform: SyncPlatform }>(
  needed: P[],
  platforms: P[],
  hasPassword: boolean | undefined,
): P[] {
  if (hasPassword !== false) return needed;
  if (needed.some((p) => p.platform === "fluxer")) return needed;
  const fluxer = platforms.find((p) => p.platform === "fluxer");
  return fluxer ? [...needed, fluxer] : needed;
}

export interface LazySyncResult {
  /** Platforms that were pushed (empty when nothing needed a push). */
  synced: SyncPlatform[];
  /** Platforms that failed to push (markers left unwritten so the next login retries). */
  failed: SyncPlatform[];
  /** True when nothing needed syncing. */
  skipped: boolean;
  error?: string;
}

// One lazy sync per user at a time: two concurrent logins must not push the
// same password twice (and the second would race the first's job).
const inFlightLazy = new Set<number>();

/** Injectable deps so the lazy sync can be tested without real hosts. */
export interface LazySyncDeps {
  /** Push the password (default: syncPlatformPasswords). */
  push?: (opts: {
    user: Pick<User, "id" | "username">;
    password: string;
    passwordHash: string;
    onlyPlatforms: SyncPlatform[];
  }) => Promise<{ jobId: number; status: string; failedStep?: string }>;
  /** Probe the Fluxer account's has_password (default: fluxerAccountHasPassword). */
  probe?: (
    db: ReturnType<typeof getDb>,
    userId: number,
  ) => Promise<boolean | undefined>;
}

/**
 * The lazy on-login sync: pushes the shared password to every external
 * identity of the user whose marker is missing or stale, then records the
 * marker for each platform that succeeded. Never throws: a failure is reported
 * in the result (and logged by the caller) and leaves the marker unwritten so
 * the next login retries. Returns quickly when there is nothing to do (the
 * common case: no DB write, no SSH, no HTTP).
 */
export async function syncPasswordForUser(
  db: ReturnType<typeof getDb>,
  user: Pick<User, "id" | "username">,
  password: string,
  currentPasswordHash: string,
  deps: LazySyncDeps = {},
): Promise<LazySyncResult> {
  // Claim the user before the Fluxer probe: two simultaneous logins must not
  // both run the admin GET (nor both push the password).
  if (inFlightLazy.has(user.id)) {
    return { synced: [], failed: [], skipped: true };
  }
  inFlightLazy.add(user.id);
  let needed: PlatformSyncDef[] = [];
  try {
    needed = platformsNeedingSync(db, user.id, currentPasswordHash);
    // The marker is the cheap answer, but it can be wrong in one direction: a
    // Fluxer account can exist with no password while the marker claims in-sync
    // (an account created by a repair/reconcile before the marker was written).
    // Fluxer records an admin audit entry per read, so the probe is throttled to
    // once per FLUXER_PROBE_INTERVAL_MS (or when the marker is missing).
    const platforms = platformsForUser(db, user.id);
    const fluxerMarker = getPasswordSync(db, user.id, "fluxer");
    if (
      shouldProbeFluxer({
        fluxerMapped: platforms.some((p) => p.platform === "fluxer"),
        alreadyNeeded: needed.some((p) => p.platform === "fluxer"),
        markerSyncedAt: fluxerMarker?.synced_at ?? null,
      })
    ) {
      const hasPassword = await (deps.probe ?? fluxerAccountHasPassword)(
        db,
        user.id,
      );
      needed = applyFluxerProbe(needed, platforms, hasPassword);
    }
    if (needed.length === 0) {
      return { synced: [], failed: [], skipped: true };
    }
    const push = deps.push ?? ((o) => syncPlatformPasswords({ ...o, createdBy: null }));
    const result = await push({
      user: { id: user.id, username: user.username },
      password,
      // The hash matching the plaintext being pushed: runJob records the
      // password_sync markers with it for the steps that actually pushed.
      passwordHash: currentPasswordHash,
      // Push only the platforms that are actually stale.
      onlyPlatforms: needed.map((p) => p.platform),
    });
    if (result.status !== "succeeded") {
      // A partial run may have pushed one platform and failed another; runJob
      // wrote markers only for the steps that succeeded, so the failed one
      // stays stale and is retried next login. Name only the platforms that
      // actually failed when the job reports which step broke; otherwise treat
      // every needed platform as failed.
      const failedPlatforms = result.failedStep
        ? needed
            .filter((p) => p.stepName === result.failedStep)
            .map((p) => p.platform)
        : [];
      const failed =
        failedPlatforms.length > 0 ? failedPlatforms : needed.map((p) => p.platform);
      // The job failed, so report nothing as synced: we cannot tell from here
      // which steps completed (a step that never ran is not "synced").
      return {
        synced: [],
        failed,
        skipped: false,
        error: `password sync job ${result.jobId} failed${result.failedStep ? ` at ${result.failedStep}` : ""}`,
      };
    }
    const synced = needed.map((p) => p.platform);
    return { synced, failed: [], skipped: false };
  } catch (err) {
    return {
      synced: [],
      failed: needed.map((p) => p.platform),
      skipped: false,
      error: err instanceof Error ? err.message : String(err),
    };
  } finally {
    inFlightLazy.delete(user.id);
  }
}

/** Forget every password_sync marker (the next login re-pushes). */
export function forgetPasswordSync(
  db: ReturnType<typeof getDb>,
  userId: number,
): void {
  deletePasswordSync(db, userId);
}

/**
 * Optional Fluxer probe: does the mapped Fluxer account have a password set?
 * Returns undefined when the platform is disabled, the user is not mapped, or
 * the probe fails (a probe failure must never block or fail a login).
 */
export async function fluxerAccountHasPassword(
  db: ReturnType<typeof getDb>,
  userId: number,
): Promise<boolean | undefined> {
  if (!FLUXER_DOMAIN) return undefined;
  const mapped = getFluxerAccount(db, userId);
  if (!mapped) return undefined;
  try {
    const user = await fluxerGetUserById(mapped.fluxer_user_id);
    return user?.hasPassword;
  } catch {
    return undefined;
  }
}

// ---------------------------------------------------------------------------
// CLI: pnpm password-sync [--forget [username]]
//
// Default (dry run): reports each individual user's external platforms as
// `in sync` (marker matches the current password hash), `needs sync` (marker
// missing or stale) or `no identity` (no external account), and exits 1 when
// any platform needs a sync (like the other reconcile scripts). `--forget
// [username]` deletes the password_sync markers (for one user, or all) so the
// next login re-pushes the password.
// ---------------------------------------------------------------------------

function isCliEntryPoint(): boolean {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return fileURLToPath(import.meta.url) === entry;
  } catch {
    return false;
  }
}

async function cli(): Promise<void> {
  const args = process.argv.slice(2);
  const db = getDb();

  if (args[0] === "--forget") {
    const username = args[1];
    if (username) {
      const user = db
        .prepare("SELECT id, username FROM users WHERE username = ?")
        .get(username) as { id: number; username: string } | undefined;
      if (!user) {
        console.error(`password-sync: no user named ${username}`);
        process.exit(1);
      }
      forgetPasswordSync(db, user.id);
      console.log(`forgot password sync markers for ${user.username}`);
      return;
    }
    db.prepare("DELETE FROM password_sync").run();
    console.log("forgot password sync markers for every user");
    return;
  }

  const users = db
    .prepare(
      "SELECT id, username, password_hash FROM users WHERE kind = 'user' AND enabled = 1 ORDER BY id ASC",
    )
    .all() as { id: number; username: string; password_hash: string }[];
  const markers = new Map<string, string>();
  for (const row of listPasswordSync(db)) {
    markers.set(`${row.user_id}:${row.platform}`, row.synced_hash);
  }

  let needs = 0;
  let inSync = 0;
  let noIdentity = 0;
  for (const u of users) {
    const platforms = platformsForUser(db, u.id);
    if (platforms.length === 0) {
      noIdentity += 1;
      console.log(`  no identity: ${u.username}`);
      continue;
    }
    for (const p of platforms) {
      const synced = markers.get(`${u.id}:${p.platform}`);
      if (synced === u.password_hash) {
        inSync += 1;
        console.log(`  in sync: ${u.username} [${p.platform}]`);
      } else {
        needs += 1;
        const why = synced === undefined ? "no marker" : "password changed since last push";
        console.log(`  needs sync: ${u.username} [${p.platform}] (${why})`);
      }
    }
  }
  console.log(
    `password-sync: ${inSync} in sync, ${needs} need sync, ${noIdentity} with no external identity`,
  );
  if (needs > 0) {
    console.log(
      "these sync on the next login; use `pnpm password-sync --forget [username]` to force a re-push",
    );
    process.exit(1);
  }
}

if (isCliEntryPoint()) {
  cli().then(
    () => process.exit(process.exitCode ?? 0),
    (err) => {
      console.error(
        `[password-sync] error: ${err instanceof Error ? err.message : String(err)}`,
      );
      process.exit(1);
    },
  );
}
