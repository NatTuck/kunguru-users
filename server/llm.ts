import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { config } from "./config";
import { getDb, listLlmKeyAccounts, setAccountLlmKey } from "./db";
import { getSshTarget, SCRIPTS_DIR, SSH_USER } from "./inventory";
import {
  hashKey,
  mintKeyToken,
  parseOllaModels,
  renderKeyEntry,
  type CatalogModel,
  type LlmKeyEntry,
} from "./llm-keys";
import { runRemote } from "./transport/run";

export type { CatalogModel };

// App-side client for the Olla LLM gateway (github.com/NatTuck/olla). The app
// owns the per-tenant keys: it mints a token, stores only its sha256 in
// `accounts.llm_key_hash`, and converges the gateway's keys file over sudo.
// Operator entries in that file (e.g. the app's own `kunguru-app` key) are
// preserved by the converge script; only entries marked with our note are
// replaced.
//
// Instance identity comes from the per-instance config (server/config.ts).
// The app's own gateway key is a secret and comes from the environment.

export const LLM_API_URL = config.llm.apiUrl;
// Endpoints a per-tenant key may be routed to (Olla `allowed_providers`).
export const LLM_PROVIDERS = config.llm.providers;
// OpenAI-compatible endpoint + default model the tenant Hermes agents use.
export const HERMES_LLM_BASE_URL = config.llm.baseUrl;
export const HERMES_MODEL = config.llm.model;
// Reasoning effort every agent asks for. Pinned per instance because a value the
// default model's backend rejects is a 400 the gateway does not fail over; see
// the field comment in server/config.ts.
export const HERMES_REASONING_EFFORT = config.llm.reasoningEffort;
// XMPP domain agents bridge into (their Snikket account lives on this domain),
// or "" when the deployment has no XMPP platform.
export const XMPP_DOMAIN = config.snikket?.domain ?? "";

// Fluxer instance domain (e.g. fluxer.<base>), or "" when the deployment has no
// Fluxer platform.
export const FLUXER_DOMAIN = config.fluxer?.domain ?? "";

const KEYS_FILE = config.llm.keysFile;
const KEY_POLICY = config.llm.keyPolicy;

export interface IssuedLlmKey {
  /** Entry name in the keys file (a `<username>-next` staging entry). */
  id: string;
  /** The bearer token, written to the agent's config. Never persisted here. */
  value: string;
  /** sha256 of the token, persisted in the DB on commit. */
  hash: string;
}

/** The app's own gateway key, used to read the model catalogue. */
function appKey(): string {
  const key = process.env.OLLA_APP_KEY?.trim();
  if (!key) {
    throw new Error(
      "OLLA_APP_KEY is not set: the app needs an Olla key (keys file entry " +
        "`kunguru-app`) to read the model catalog",
    );
  }
  return key;
}

/** Lists the models the app's key can see at the gateway. */
export async function listCatalogModels(): Promise<CatalogModel[]> {
  const res = await fetch(`${LLM_API_URL}/olla/models`, {
    headers: { Authorization: `Bearer ${appKey()}` },
    signal: AbortSignal.timeout(15_000),
  });
  const text = await res.text();
  if (!res.ok) {
    throw new Error(`olla models: HTTP ${res.status} ${text.slice(0, 300)}`);
  }
  let body: unknown;
  try {
    body = text ? JSON.parse(text) : {};
  } catch {
    throw new Error("olla models: response was not JSON");
  }
  return parseOllaModels(body);
}

// --- keys file converge ----------------------------------------------------

// Staging entries for runs in flight (keyed by account id). A run stages
// `<username>-next` with the new token, then commits it to `<username>` only
// after every step succeeded, so a failed run leaves the old key working.
interface PendingKey {
  accountId: number;
  name: string;
  hash: string;
}

const pending = new Map<number, PendingKey>();

// The keys file is one document shared by every account, so converges are
// serialized: two concurrent provisions must not interleave read-modify-write.
let chain: Promise<unknown> = Promise.resolve();

function withLock<T>(fn: () => Promise<T>): Promise<T> {
  const next = chain.then(fn, fn);
  chain = next.then(
    () => undefined,
    () => undefined,
  );
  return next;
}

function entryFor(name: string, hash: string): LlmKeyEntry {
  return {
    name,
    hash,
    allowedModels: ["*"],
    allowedProviders: LLM_PROVIDERS,
    maxConcurrent: KEY_POLICY.maxConcurrent,
    requestsPerMinute: KEY_POLICY.requestsPerMinute,
    tokensPerDay: KEY_POLICY.tokensPerDay,
  };
}

/**
 * The full desired app-managed set: every account with a stored hash, plus any
 * staged entry. `override` replaces one account's entry (used to compute the
 * next file state without touching the DB first).
 */
function desiredEntries(
  override?: { accountId: number; entry: LlmKeyEntry | null },
): LlmKeyEntry[] {
  const db = getDb();
  const entries: LlmKeyEntry[] = [];
  for (const row of listLlmKeyAccounts(db)) {
    if (override && override.accountId === row.account_id) {
      if (override.entry) entries.push(override.entry);
      continue;
    }
    if (!row.llm_key_hash) continue;
    entries.push(entryFor(row.llm_key_id ?? row.username, row.llm_key_hash));
  }
  for (const p of pending.values()) {
    if (override && override.accountId === p.accountId) {
      if (override.entry) entries.push(override.entry);
      continue;
    }
    entries.push(entryFor(p.name, p.hash));
  }
  return entries;
}

async function runConverge(
  entries: LlmKeyEntry[],
  mode: "apply" | "check",
): Promise<{ ok: boolean; output: string }> {
  let script: string;
  try {
    script = await readFile(join(SCRIPTS_DIR, "llm/ensure-keys.sh"), "utf8");
  } catch {
    throw new Error("llm/ensure-keys.sh is missing from the deployment");
  }
  const res = await runRemote({
    sshUser: SSH_USER,
    sshTarget: getSshTarget(config.gatewayHost),
    script,
    env: {
      KEYS_FILE,
      MODE: mode,
      ENTRIES_B64: Buffer.from(
        entries.map(renderKeyEntry).join(""),
        "utf8",
      ).toString("base64"),
    },
    timeoutMs: 60_000,
  });
  const output = res.output.trim();
  const ok = res.exitCode === 0;
  if (!ok && mode === "apply") {
    const why = res.timedOut ? "timed out" : `exit ${res.exitCode}`;
    throw new Error(`could not converge ${KEYS_FILE} (${why}): ${output}`);
  }
  return { ok, output };
}

/** Converges the keys file from DB state (also used by the cleanup script). */
export function convergeKeys(
  mode: "apply" | "check" = "apply",
): Promise<{ ok: boolean; output: string }> {
  return withLock(() => runConverge(desiredEntries(), mode));
}

/**
 * Reads the gateway's key entries (`name`, `sha256`) without changing anything.
 * Used by the one-time backfill that adopts keys minted before the app owned
 * the file.
 */
export function readKeysFile(): Promise<
  { name: string; hash: string; managed: boolean }[]
> {
  return withLock(async () => {
    let script: string;
    try {
      script = await readFile(join(SCRIPTS_DIR, "llm/ensure-keys.sh"), "utf8");
    } catch {
      throw new Error("llm/ensure-keys.sh is missing from the deployment");
    }
    const res = await runRemote({
      sshUser: SSH_USER,
      sshTarget: getSshTarget(config.gatewayHost),
      script,
      env: { KEYS_FILE, MODE: "read", ENTRIES_B64: "" },
      timeoutMs: 60_000,
    });
    if (res.exitCode !== 0) {
      throw new Error(
        `could not read ${KEYS_FILE}: ${res.output.trim() || `exit ${res.exitCode}`}`,
      );
    }
    const out: { name: string; hash: string; managed: boolean }[] = [];
    for (const line of res.output.split("\n")) {
      const [name, hash, managed] = line.split("\t");
      if (name && hash && /^[0-9a-f]{64}$/.test(hash.trim())) {
        out.push({
          name: name.trim(),
          hash: hash.trim(),
          managed: managed?.trim() === "1",
        });
      }
    }
    return out;
  });
}

/**
 * Stages a fresh key for an account and converges it as `<username>-next`.
 * The token is returned once; the caller writes it to the agent and then calls
 * `commitLlmKey` (success) or `discardLlmKey` (failure).
 */
export function issueLlmKey(opts: {
  accountId: number;
  username: string;
}): Promise<IssuedLlmKey> {
  return withLock(async () => {
    const token = mintKeyToken();
    const hash = hashKey(token);
    const name = `${opts.username}-next`;
    pending.set(opts.accountId, { accountId: opts.accountId, name, hash });
    try {
      await runConverge(desiredEntries(), "apply");
    } catch (err) {
      pending.delete(opts.accountId);
      throw err;
    }
    return { id: name, value: token, hash };
  });
}

/** Promotes a staged key to the account's stable entry (name = username). */
export function commitLlmKey(opts: {
  accountId: number;
  username: string;
  hash: string;
}): Promise<void> {
  return withLock(async () => {
    const entry = entryFor(opts.username, opts.hash);
    await runConverge(
      desiredEntries({ accountId: opts.accountId, entry }),
      "apply",
    );
    pending.delete(opts.accountId);
    setAccountLlmKey(getDb(), opts.accountId, opts.username, opts.hash);
  });
}

/** Drops a staged key after a failed run (the previous key stays in force). */
export function discardLlmKey(accountId: number): Promise<void> {
  return withLock(async () => {
    if (!pending.has(accountId)) return;
    pending.delete(accountId);
    try {
      await runConverge(desiredEntries(), "apply");
    } catch (err) {
      // A leftover staging entry is harmless (nobody holds its token) and the
      // cleanup script removes it; never fail the caller's error path.
      console.error("could not drop a staged llm key:", err);
    }
  });
}

/** Revokes an account's key (disable / delete). */
export function retireLlmKey(opts: {
  accountId: number;
  username: string;
}): Promise<void> {
  return withLock(async () => {
    await runConverge(
      desiredEntries({ accountId: opts.accountId, entry: null }),
      "apply",
    );
    pending.delete(opts.accountId);
    setAccountLlmKey(getDb(), opts.accountId, null, null);
  });
}

/** Re-issues a key for an existing account (used by the rotation script). */
export async function rotateLlmKey(opts: {
  accountId: number;
  username: string;
}): Promise<IssuedLlmKey> {
  const key = await issueLlmKey(opts);
  await commitLlmKey({
    accountId: opts.accountId,
    username: opts.username,
    hash: key.hash,
  });
  return key;
}
