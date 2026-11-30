import { getDb, setAccountLlmKey } from "./db";
import { readKeysFile } from "./llm";

// One-time adoption of gateway keys that were minted before the app owned the
// keys file (the original gateway migration wrote them by hand).
//
// Matches a file entry to an account by entry name == username, then stores the
// entry name + sha256 on the account. Existing hashes are left alone unless
// --force is passed. Operator entries (no matching account) are reported and
// never touched.
//
// Usage: pnpm llm-backfill [--apply] [--force]
//        (default is a dry run: report what would change)

const apply = process.argv.includes("--apply");
const force = process.argv.includes("--force");

interface Row {
  account_id: number;
  username: string;
  llm_key_id: string | null;
  llm_key_hash: string | null;
}

async function main(): Promise<void> {
  const db = getDb();
  const rows = db
    .prepare(
      `SELECT a.id AS account_id, u.username AS username,
              a.llm_key_id AS llm_key_id, a.llm_key_hash AS llm_key_hash
       FROM accounts a JOIN users u ON u.id = a.user_id
       ORDER BY a.id ASC`,
    )
    .all() as Row[];

  const entries = await readKeysFile();
  const byName = new Map(entries.map((e) => [e.name, e.hash]));

  let adopted = 0;
  let unchanged = 0;
  let missing = 0;
  const matched = new Set<string>();

  for (const row of rows) {
    const hash = byName.get(row.username);
    if (!hash) {
      missing += 1;
      console.log(`  no key in file: ${row.username} (mint one when needed)`);
      continue;
    }
    matched.add(row.username);
    if (row.llm_key_hash === hash && row.llm_key_id === row.username) {
      unchanged += 1;
      continue;
    }
    if (row.llm_key_hash && !force) {
      console.log(
        `  differs, keeping db hash: ${row.username} (pass --force to adopt the file's)`,
      );
      continue;
    }
    adopted += 1;
    console.log(
      `${apply ? "[set]   " : "[would] "} ${row.username} <- ${hash.slice(0, 12)}…`,
    );
    if (apply) {
      setAccountLlmKey(db, row.account_id, row.username, hash);
    }
  }

  for (const e of entries) {
    if (!matched.has(e.name)) {
      console.log(
        `  ${e.managed ? "orphan app entry" : "operator entry"} (not an account): ${e.name}`,
      );
    }
  }

  console.log(
    `[llm-backfill] ${apply ? "applied" : "dry run"}: ` +
      `${adopted} adopted, ${unchanged} unchanged, ${missing} without a key`,
  );
  if (!apply) console.log("[llm-backfill] re-run with --apply to write the DB");
}

main().then(
  () => process.exit(0),
  (err) => {
    console.error(
      `[llm-backfill] error: ${err instanceof Error ? err.message : String(err)}`,
    );
    process.exit(1);
  },
);
