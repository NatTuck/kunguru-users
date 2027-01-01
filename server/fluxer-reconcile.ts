import {
  ADMIN_USERNAME,
  getDb,
  listFluxerAccounts,
  upsertFluxerAccount,
} from "./db";
import { FLUXER_DOMAIN } from "./llm";
import {
  fluxerCreateUser,
  fluxerListUsers,
  fluxerScheduleDeletion,
} from "./fluxer";

// Reconcile the Fluxer account set with the kunguru users: one Fluxer account
// per individual kunguru user (users.kind = 'user'), no extras.
//
// Owners are individual users that have a provisioned account (an `accounts`
// row). Groups never get a Fluxer account. The Fluxer username is the kunguru
// username; the mapping is recorded in `fluxer_accounts`.
//
// The Fluxer instance's admin account (`kunguru`, ADMIN_USERNAME in db.ts) is
// expected to exist whether or not the kunguru user has an accounts row yet:
// it is reported as an admin note, never as an extra to close, and --close-extras
// refuses to touch it (or any account holding the `*` ACL).
//
// Usage: pnpm fluxer-reconcile [--apply] [--close-extras]
//   (default is a dry run: report what would change)
//   --apply         create missing Fluxer accounts and adopt existing ones by
//                   username (record the mapping)
//   --close-extras  with --apply: close Fluxer accounts that have no kunguru
//                   owner (PUT /admin/users/:id/deletion {immediate:true}) —
//                   irreversible, never implied by --apply alone, and never
//                   applied to the admin or a full-capability account

const apply = process.argv.includes("--apply");
const closeExtras = process.argv.includes("--close-extras");

interface OwnerRow {
  id: number;
  username: string;
}

/** The instance admin (or any `*`-ACL account) is never closed. */
function isProtectedAccount(u: {
  username: string;
  acls?: string[];
}): boolean {
  return u.username === ADMIN_USERNAME || (u.acls ?? []).includes("*");
}

async function main(): Promise<void> {
  if (!FLUXER_DOMAIN) {
    console.log("no fluxer block in the instance config: nothing to reconcile");
    return;
  }
  const db = getDb();

  // Individual users with a provisioned account (groups excluded).
  const owners = db
    .prepare(
      `SELECT DISTINCT u.id AS id, u.username AS username
       FROM users u JOIN accounts a ON a.user_id = u.id
       WHERE u.kind = 'user'
       ORDER BY u.id ASC`,
    )
    .all() as OwnerRow[];
  const ownerIds = new Set(owners.map((o) => o.id));
  const ownerNames = new Map(owners.map((o) => [o.username, o.id]));

  const mapped = listFluxerAccounts(db);
  const mappedByUser = new Map(mapped.map((m) => [m.user_id, m]));
  const fluxerUsers = await fluxerListUsers();
  const fluxerByName = new Map(fluxerUsers.map((u) => [u.username, u]));
  const fluxerById = new Map(fluxerUsers.map((u) => [u.id, u]));

  let drift = 0;

  // (a) owners with no Fluxer account / no mapping.
  for (const owner of owners) {
    const m = mappedByUser.get(owner.id);
    const byName = fluxerByName.get(owner.username);
    if (m && fluxerById.has(m.fluxer_user_id)) {
      if (m.fluxer_username !== owner.username) {
        console.log(`  mapping username drift: user ${owner.username} -> fluxer ${m.fluxer_username}`);
        drift += 1;
      }
      continue;
    }
    if (byName) {
      drift += 1;
      if (m) {
        console.log(`  mapped Fluxer account gone: user ${owner.username} (recorded ${m.fluxer_user_id})`);
      } else {
        console.log(`  adopt existing fluxer account: ${owner.username} (${byName.id})`);
      }
      if (apply) {
        upsertFluxerAccount(db, owner.id, byName.id, byName.username);
        console.log(`    recorded mapping for ${owner.username} -> ${byName.id}`);
      }
      continue;
    }
    drift += 1;
    console.log(`  missing fluxer account: ${owner.username}`);
    if (apply) {
      const made = await fluxerCreateUser(owner.username);
      upsertFluxerAccount(db, owner.id, made.id, made.username);
      console.log(
        `    created fluxer account ${made.username} (${made.id}) — no password yet; reset-password sets it`,
      );
    }
  }

  // (b) mappings whose user is gone / not an owner.
  for (const m of mapped) {
    if (ownerIds.has(m.user_id)) continue;
    drift += 1;
    console.log(
      `  stale mapping: fluxer ${m.fluxer_username} (${m.fluxer_user_id}) -> user id ${m.user_id} (no provisioned individual user)`,
    );
    if (apply) {
      db.prepare("DELETE FROM fluxer_accounts WHERE user_id = ?").run(m.user_id);
      console.log("    dropped stale mapping");
    }
  }

  // (c) Fluxer accounts with no kunguru owner (extras).
  const extras = fluxerUsers.filter(
    (u) => !ownerNames.has(u.username) && !mapped.some((m) => m.fluxer_user_id === u.id),
  );
  for (const u of extras) {
    if (isProtectedAccount(u)) {
      // The instance admin is expected even before the kunguru user has an
      // accounts row: a note, never drift to close.
      console.log(
        `  admin (expected): fluxer account ${u.username} (${u.id}) — no kunguru owner yet; not an extra`,
      );
      continue;
    }
    if (u.pendingDeletion) {
      // Already closed by an earlier run: Fluxer keeps listing the account
      // until its scheduled deletion completes (pending_deletion_at set).
      console.log(
        `  extra fluxer account (no kunguru owner, deletion already scheduled): ${u.username} (${u.id})`,
      );
      continue;
    }
    drift += 1;
    console.log(`  extra fluxer account (no kunguru owner): ${u.username} (${u.id})`);
    if (apply && closeExtras) {
      // Belt and braces: the loop above already skipped every protected
      // account, but re-check right before an irreversible call.
      if (isProtectedAccount(u)) {
        console.log(`    REFUSING to close protected account ${u.username}`);
        continue;
      }
      await fluxerScheduleDeletion(u.id);
      console.log(`    closed fluxer account ${u.username}`);
    } else if (apply) {
      console.log("    left alone (pass --close-extras to close it)");
    }
  }

  if (drift === 0) {
    console.log(`fluxer reconcile: in sync (${owners.length} owners, ${fluxerUsers.length} fluxer accounts)`);
    return;
  }
  console.log(
    `fluxer reconcile: ${drift} drift item(s)${apply ? "" : " (dry run; pass --apply to change)"}`,
  );
  if (!apply) process.exit(1);
}

main().catch((err) => {
  console.error(err instanceof Error ? err.message : String(err));
  process.exit(1);
});
