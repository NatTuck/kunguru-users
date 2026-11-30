import { getDb, listLlmKeyAccounts } from "./db";
import { convergeKeys, readKeysFile } from "./llm";

// Converges the gateway's Olla keys file to the app's DB state.
//
// App-managed entries (those marked `note: "kunguru-users"`) are rewritten from
// the DB; operator entries (e.g. `kunguru-app`) are preserved. Orphans -- an app
// entry whose account has no key, or a stale `<username>-next` staging entry --
// disappear on apply.
//
// Usage: pnpm llm-cleanup-keys [--check|--apply]
//        (default is --check: report drift, change nothing; exits 1 on drift)

const apply = process.argv.includes("--apply");

async function main(): Promise<void> {
  const db = getDb();
  const accounts = listLlmKeyAccounts(db);
  const fileEntries = await readKeysFile();

  const wanted = new Set(accounts.map((a) => a.llm_key_id ?? a.username));
  const inFile = new Set(fileEntries.map((e) => e.name));

  const orphans = fileEntries.filter((e) => e.managed && !wanted.has(e.name));
  const operators = fileEntries.filter((e) => !e.managed);
  const missing = accounts.filter(
    (a) => !inFile.has(a.llm_key_id ?? a.username),
  );

  console.log(
    `[llm-cleanup] db keys: ${accounts.length}, file entries: ${fileEntries.length}`,
  );
  for (const o of operators) {
    console.log(`  operator entry (preserved): ${o.name}`);
  }
  for (const o of orphans) {
    console.log(`  orphan (${apply ? "dropped" : "would drop"}): ${o.name}`);
  }
  for (const m of missing) {
    console.log(`  missing in file (${apply ? "written" : "would write"}): ${m.username}`);
  }

  const result = await convergeKeys(apply ? "apply" : "check");
  console.log(result.output);
  if (!apply) {
    console.log(
      "[llm-cleanup] dry run; re-run with --apply to converge the keys file",
    );
  }
  if (!result.ok) process.exitCode = 1;
}

main().then(
  () => process.exit(process.exitCode ?? 0),
  (err) => {
    console.error(
      `[llm-cleanup] error: ${err instanceof Error ? err.message : String(err)}`,
    );
    process.exit(1);
  },
);
