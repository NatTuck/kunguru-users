// App-side client for the Fluxer instance's ADMIN HTTP API.
//
// Fluxer is an optional messaging platform (an instance JSON `fluxer` block);
// when present, every individual kunguru user gets exactly one Fluxer account
// (username == kunguru username; see server/provision.ts fluxer-account step).
// Groups never get one.
//
// The app authenticates with a full-capability ("*") admin API key minted once
// by the bootstrap (scripts/bootstrap/ensure-fluxer.sh) and delivered via the
// app env (FLUXER_API_KEY, copied from /etc/kunguru/fluxer/api-key.env).
//
// The API is reached through Fluxer's own edge on the gateway host: the edge
// strips /api and the API mounts its routes at /v1, so the base URL is
// http://127.0.0.1:8080/api/v1 (the loopback port nginx proxies to). Override
// with FLUXER_API_URL when the app and gateway are not co-located.

/** The Fluxer instance's API base URL (the edge's /api/v1 on loopback). */
export const FLUXER_API_URL =
  process.env.FLUXER_API_URL?.trim() || "http://127.0.0.1:8080/api/v1";

/** The app's admin API key (`Authorization: Admin fa_...`). */
export function fluxerApiKey(): string {
  const key = process.env.FLUXER_API_KEY?.trim();
  if (!key) {
    throw new Error(
      "FLUXER_API_KEY is not set: the Fluxer admin API key lives in " +
        "/etc/kunguru/fluxer/api-key.env on the gateway host; copy it into " +
        "~/.config/kunguru-users.env (see notes/deploy.md)",
    );
  }
  return key;
}

export interface FluxerUser {
  id: string;
  username: string;
  /** Admin ACLs the account holds (only populated by fluxerListUsers). */
  acls?: string[];
  /** True when the account has a deletion scheduled (pending_deletion_at set). */
  pendingDeletion?: boolean;
  /** Whether the account has a password set (only populated by the lookups). */
  hasPassword?: boolean;
}

/**
 * A non-2xx response (or a 2xx with a non-JSON body) from the Fluxer admin
 * API. `status` is the HTTP status so callers can distinguish "not found" from
 * auth/rate-limit/server failures.
 */
export class FluxerApiError extends Error {
  readonly status: number;
  readonly method: string;
  readonly path: string;
  readonly body: string;

  constructor(
    status: number,
    method: string,
    path: string,
    body: string,
    note?: string,
  ) {
    super(
      `fluxer ${method} ${path} ${note ?? `failed (${status})`}: ${body.slice(0, 500)}`,
    );
    this.name = "FluxerApiError";
    this.status = status;
    this.method = method;
    this.path = path;
    this.body = body;
  }
}

const TIMEOUT_MS = 30_000;

async function fluxerRequest<T>(
  method: string,
  path: string,
  opts: { body?: unknown; auth?: "admin" | "none" } = {},
): Promise<T> {
  const auth = opts.auth ?? "admin";
  const headers: Record<string, string> = { Accept: "application/json" };
  if (auth === "admin") headers.Authorization = `Admin ${fluxerApiKey()}`;
  let payload: string | undefined;
  if (opts.body !== undefined) {
    headers["Content-Type"] = "application/json";
    payload = JSON.stringify(opts.body);
  }
  const res = await fetch(`${FLUXER_API_URL}${path}`, {
    method,
    headers,
    body: payload,
    signal: AbortSignal.timeout(TIMEOUT_MS),
  });
  const text = await res.text();
  if (!res.ok) {
    throw new FluxerApiError(res.status, method, path, text);
  }
  if (!text) return {} as T;
  try {
    return JSON.parse(text) as T;
  } catch {
    // A 200 with a non-JSON body (an HTML error page from the edge, say) is a
    // Fluxer failure, not a parse bug: report the method/path like any other.
    throw new FluxerApiError(
      res.status,
      method,
      path,
      text,
      "returned a non-JSON body",
    );
  }
}

/** A Fluxer account as the admin API reports it (subset we care about). */
interface FluxerAdminUser {
  id: string;
  username: string;
  acls?: string[];
  pending_deletion_at?: string | null;
  deletion_reason_code?: number | null;
  has_password?: boolean;
}

function toFluxerUser(u: FluxerAdminUser): FluxerUser {
  return {
    id: String(u.id),
    username: u.username,
    acls: Array.isArray(u.acls) ? u.acls : undefined,
    pendingDeletion: Boolean(u.pending_deletion_at),
    hasPassword: typeof u.has_password === "boolean" ? u.has_password : undefined,
  };
}

/**
 * Look up a Fluxer user by exact username. Returns null only when no account
 * has that name (404 from the lookup, or an empty result list). Every other
 * failure (401/403 auth, 429 rate limit, 5xx, network) is rethrown — masking
 * those as "no account" would create duplicate accounts or silently skip work.
 */
export async function fluxerFindUserByUsername(
  username: string,
): Promise<FluxerUser | null> {
  const q = encodeURIComponent(username);
  let data: { users?: FluxerAdminUser[] };
  try {
    data = await fluxerRequest<{ users?: FluxerAdminUser[] }>(
      "GET",
      `/admin/users?resolve=${q}`,
    );
  } catch (err) {
    if (err instanceof FluxerApiError && err.status === 404) return null;
    throw err;
  }
  const hit = (data.users ?? []).find((u) => u.username === username);
  return hit ? toFluxerUser(hit) : null;
}

/**
 * Look up a Fluxer user by id (`GET /admin/users/:id`). The API answers with
 * `{ users: [...] }` (an empty array for an unknown id), not a bare user.
 * Returns null for 404 / an empty list and rethrows every other failure, like
 * the username lookup.
 */
export async function fluxerGetUserById(id: string): Promise<FluxerUser | null> {
  try {
    const data = await fluxerRequest<{ users?: FluxerAdminUser[] }>(
      "GET",
      `/admin/users/${encodeURIComponent(id)}`,
    );
    const hit = (data.users ?? [])[0];
    return hit ? toFluxerUser(hit) : null;
  } catch (err) {
    if (err instanceof FluxerApiError && err.status === 404) return null;
    throw err;
  }
}

/** Every Fluxer account (paged). Used by the reconcile script. */
export async function fluxerListUsers(): Promise<FluxerUser[]> {
  const out: FluxerUser[] = [];
  const limit = 200;
  let offset = 0;
  for (;;) {
    const data = await fluxerRequest<{
      users?: FluxerAdminUser[];
      total?: number;
    }>("GET", `/admin/users?q=*&limit=${limit}&offset=${offset}`);
    const page = data.users ?? [];
    for (const u of page) out.push(toFluxerUser(u));
    // Stop on a short page rather than trusting `total` (it can be stale or
    // under-reported, which would truncate the list and misreport extras).
    if (page.length < limit) break;
    offset += page.length;
  }
  return out;
}

/** Create a Fluxer account. Returns the user and its one-time reset link. */
export async function fluxerCreateUser(
  username: string,
): Promise<FluxerUser & { resetUrl: string }> {
  const data = await fluxerRequest<{
    user: FluxerAdminUser;
    password_reset?: { url?: string };
  }>("POST", "/admin/users", { body: { username } });
  return {
    id: String(data.user.id),
    username: data.user.username,
    resetUrl: data.password_reset?.url ?? "",
  };
}

/** Mint a one-time password reset link for a Fluxer account. */
export async function fluxerResetLink(userId: string): Promise<string> {
  const data = await fluxerRequest<{ url?: string }>(
    "POST",
    `/admin/users/${encodeURIComponent(userId)}/password-reset-link`,
  );
  if (!data.url) throw new Error("fluxer returned no password reset link");
  return data.url;
}

/** Extract the reset token from `<base>/reset/?token=<token>`. */
export function resetTokenFromUrl(url: string): string {
  const m = /[?&#]token=([^&#]+)/.exec(url);
  if (!m) throw new Error("fluxer reset link has no token parameter");
  return decodeURIComponent(m[1]);
}

/**
 * Set a Fluxer account's password through a one-time reset link. The reset
 * endpoint is not captcha-gated (sign-in is, so this is the app's path).
 */
export async function fluxerSetPassword(
  userId: string,
  password: string,
): Promise<void> {
  const url = await fluxerResetLink(userId);
  const token = resetTokenFromUrl(url);
  await fluxerRequest<{ token?: string }>("POST", "/auth/reset", {
    body: { token, password },
    auth: "none",
  });
}

/** Rename a Fluxer account (username only). */
export async function fluxerRenameUser(
  userId: string,
  username: string,
): Promise<void> {
  await fluxerRequest("PATCH", `/admin/users/${encodeURIComponent(userId)}/username`, {
    body: { username },
  });
}

/** Sign a Fluxer account out of every session. */
export async function fluxerTerminateSessions(userId: string): Promise<void> {
  await fluxerRequest("DELETE", `/admin/users/${encodeURIComponent(userId)}/sessions`);
}

/** Fallback deletion delay when the instance refuses `immediate: true`. */
const DELETION_FALLBACK_DAYS = 14;

/**
 * Close and delete a Fluxer account. Fluxer has no instant hard-delete: the
 * admin deletion endpoint schedules it, and `immediate: true` (self-hosted
 * only) deletes now. Irreversible — only the reconcile `--close-extras` path
 * calls this.
 *
 * `immediate` is self-hosted only: if the instance answers 400 saying it is
 * unavailable, retry with the ordinary scheduled deletion (14 days; Fluxer
 * raises anything shorter on self-hosted instances anyway).
 */
export async function fluxerScheduleDeletion(userId: string): Promise<void> {
  const path = `/admin/users/${encodeURIComponent(userId)}/deletion`;
  try {
    await fluxerRequest("PUT", path, {
      body: {
        days_until_deletion: 1,
        immediate: true,
        basis: { type: "housekeeping" },
      },
    });
  } catch (err) {
    if (!(err instanceof FluxerApiError) || err.status !== 400) throw err;
    await fluxerRequest("PUT", path, {
      body: {
        days_until_deletion: DELETION_FALLBACK_DAYS,
        basis: { type: "housekeeping" },
      },
    });
  }
}
