import { existsSync, readFileSync } from "node:fs";
import { dirname, isAbsolute, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

// Per-instance configuration. This app has NO built-in instance defaults: every
// deployment-specific value (domains, endpoints, providers, hosts) is read from
// a per-instance JSON file, and the process refuses to start if any required
// value is missing. That is deliberate — a fallback would let one deployment
// silently adopt another's identity (e.g. pointing agents at a different
// gateway). See notes/initial-setup.md and deploy/instances/.
//
// The file is selected by KUNGURU_INSTANCE (name -> deploy/instances/<name>.json)
// or KUNGURU_CONFIG (explicit path). Secrets are NOT read here; they stay on the
// host (the Olla app key in the service env, the keys file itself).

const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

export type HostRole = "user-server" | "gateway" | "admin";
const HOST_ROLES: readonly HostRole[] = ["user-server", "gateway", "admin"];

export interface InstanceHost {
  name: string;
  role: HostRole;
  sshTarget: string;
}

// Per-tenant LLM key limits written to the Olla keys file. 0 = unlimited.
export interface LlmKeyPolicy {
  maxConcurrent: number;
  requestsPerMinute: number;
  tokensPerDay: number;
}

// Hermes's reasoning-effort levels (hermes_constants.VALID_REASONING_EFFORTS).
// "none" is not one of them: it disables reasoning and Hermes spells that
// separately, so it is refused here rather than silently meaning "default".
export type ReasoningEffort =
  | "minimal"
  | "low"
  | "medium"
  | "high"
  | "xhigh"
  | "max"
  | "ultra";
const REASONING_EFFORTS: readonly ReasoningEffort[] = [
  "minimal",
  "low",
  "medium",
  "high",
  "xhigh",
  "max",
  "ultra",
];
// What the fleet converges to unless an instance says otherwise. "low" is the
// only level every backend behind the default model accepts: DeepSeek V4.1
// rejects "medium" (400, not failed over) and pegasus's chat template errors on
// "high".
export const DEFAULT_REASONING_EFFORT: ReasoningEffort = "low";

// An optional messaging platform hosted on a host in `hosts`. Present = the
// deployment runs that platform (and its provisioning steps); absent = it does
// not. Both fields are required inside a block, and `host` must be the gateway
// host: the platform's nginx vhost lives there.
export interface PlatformConfig {
  host: string;
  domain: string;
}

export interface InstanceConfig {
  domain: string;
  cookieDomain: string;
  acmeEmail: string;
  sitesCert: string;
  // Static-site label of the instance's documentation site (default "docs").
  docsSite: string;
  gatewayWgIp: string;
  gatewayHost: string;
  sshUser: string;
  // Snikket (XMPP) and Fluxer are optional: absent = disabled. The legacy flat
  // keys `snikketHost`/`xmppDomain` are rejected (see validate).
  snikket?: PlatformConfig;
  fluxer?: PlatformConfig;
  llm: {
    // Olla's loopback admin/proxy origin on the gateway host.
    apiUrl: string;
    // OpenAI-compatible endpoint the Hermes agents are pointed at (`/v1`).
    baseUrl: string;
    // Endpoint names a per-tenant key may be routed to (`allowed_providers`).
    providers: string[];
    // Default model id; a provider-independent Olla alias (e.g. `default-model`).
    model: string;
    // Reasoning effort the agents ask for (agent.reasoning_effort in Hermes).
    // Every backend the default model can resolve to has to accept it: the
    // gateway's first endpoint rejects values outside its own set outright, and
    // a rejected value is a 400 the proxy does not fail over. Pinned here rather
    // than left at Hermes's "medium" default for that reason.
    reasoningEffort: ReasoningEffort;
    // Absolute path of the Olla keys file on the gateway host.
    keysFile: string;
    keyPolicy: LlmKeyPolicy;
  };
  hosts: InstanceHost[];
  runtime: {
    port: number;
    host: string;
    /** Unix socket for the nginx auth subrequest ("" = loopback TCP). */
    authSocket: string;
  };
  // Absolute path the config was loaded from (useful in diagnostics).
  source: string;
}

function resolveConfigPath(): string {
  const explicit = process.env.KUNGURU_CONFIG?.trim();
  if (explicit) {
    return isAbsolute(explicit) ? explicit : resolve(process.cwd(), explicit);
  }
  const instance = process.env.KUNGURU_INSTANCE?.trim();
  if (!instance) {
    throw new Error(
      "no instance config: set KUNGURU_INSTANCE=<name> (reads deploy/instances/<name>.json) " +
        "or KUNGURU_CONFIG=<path>. This app has no built-in instance defaults.",
    );
  }
  return join(REPO_ROOT, "deploy", "instances", `${instance}.json`);
}

type Problem = string;

function str(raw: Record<string, unknown>, key: string, problems: Problem[]): string {
  const v = raw[key];
  if (typeof v !== "string" || !v.trim()) {
    problems.push(`"${key}" must be a non-empty string`);
    return "";
  }
  return v.trim();
}

// Optional non-negative integer, falling back to the caller's default.
function nonNegInt(
  raw: Record<string, unknown>,
  key: string,
  fallback: number,
  problems: Problem[],
  prefix: string,
): number {
  const v = raw[key];
  if (v === undefined) return fallback;
  if (typeof v !== "number" || !Number.isInteger(v) || v < 0) {
    problems.push(`"${prefix}.${key}" must be a non-negative integer`);
    return fallback;
  }
  return v;
}

function validate(raw: unknown, source: string): InstanceConfig {
  const problems: Problem[] = [];
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) {
    throw new Error(`instance config ${source} must be a JSON object`);
  }
  const r = raw as Record<string, unknown>;

  const domain = str(r, "domain", problems);
  const acmeEmail = str(r, "acmeEmail", problems);
  const sitesCert = str(r, "sitesCert", problems);
  // A single-host deployment has no VPN, so this is validated after the hosts
  // are known: it is required only when some host is not the app's own machine.
  const gatewayWgIp =
    typeof r.gatewayWgIp === "string" ? r.gatewayWgIp.trim() : "";
  const docsSite =
    typeof r.docsSite === "string" && r.docsSite.trim()
      ? r.docsSite.trim()
      : "docs";
  const gatewayHost = str(r, "gatewayHost", problems);

  // Optional platform blocks. The old flat Snikket keys are refused rather than
  // silently ignored, so a half-migrated config cannot start with XMPP off.
  if (r.snikketHost !== undefined || r.xmppDomain !== undefined) {
    problems.push(
      `the flat keys "snikketHost"/"xmppDomain" were replaced by a "snikket" block: ` +
        `{ "host": "<gateway host>", "domain": "chat.<domain>" }`,
    );
  }
  const platformBlock = (
    key: "snikket" | "fluxer",
  ): PlatformConfig | undefined => {
    const rawBlock = r[key];
    if (rawBlock === undefined) return undefined;
    if (typeof rawBlock !== "object" || rawBlock === null || Array.isArray(rawBlock)) {
      problems.push(`"${key}" must be an object with host and domain`);
      return undefined;
    }
    const b = rawBlock as Record<string, unknown>;
    const host = typeof b.host === "string" ? b.host.trim() : "";
    const pdomain = typeof b.domain === "string" ? b.domain.trim() : "";
    if (!host) problems.push(`"${key}.host" is required`);
    if (!pdomain) problems.push(`"${key}.domain" is required`);
    if (!host || !pdomain) return undefined;
    return { host, domain: pdomain };
  };
  const snikket = platformBlock("snikket");
  const fluxer = platformBlock("fluxer");

  // cookieDomain is optional; when absent it derives from domain (no literal).
  // Historical name: it is the login app's own host (`users.<domain>`), not the
  // session cookie's scope (that is `domain`).
  const cookieDomain =
    typeof r.cookieDomain === "string" && r.cookieDomain.trim()
      ? r.cookieDomain.trim()
      : domain
        ? `users.${domain}`
        : "";

  const sshUser =
    typeof r.sshUser === "string" && r.sshUser.trim() ? r.sshUser.trim() : "kunguru";

  const llmRaw = r.llm;
  const llm = {
    apiUrl: "",
    baseUrl: "",
    providers: [] as string[],
    model: "",
    reasoningEffort: DEFAULT_REASONING_EFFORT as ReasoningEffort,
    keysFile: "",
    keyPolicy: { maxConcurrent: 16, requestsPerMinute: 600, tokensPerDay: 0 },
  };
  if (typeof llmRaw !== "object" || llmRaw === null) {
    problems.push(
      `"llm" must be an object with apiUrl/baseUrl/providers/model/keysFile`,
    );
  } else {
    const l = llmRaw as Record<string, unknown>;
    llm.apiUrl = str(l, "apiUrl", problems);
    llm.baseUrl = str(l, "baseUrl", problems);
    llm.model = str(l, "model", problems);
    // Optional: absent means the fleet default (DEFAULT_REASONING_EFFORT).
    if (l.reasoningEffort !== undefined) {
      const effort = typeof l.reasoningEffort === "string" ? l.reasoningEffort.trim().toLowerCase() : "";
      if (!REASONING_EFFORTS.includes(effort as ReasoningEffort)) {
        problems.push(
          `"llm.reasoningEffort" must be one of ${REASONING_EFFORTS.join(", ")} (got ${JSON.stringify(l.reasoningEffort)})`,
        );
      } else {
        llm.reasoningEffort = effort as ReasoningEffort;
      }
    }
    llm.keysFile = str(l, "keysFile", problems);
    if (llm.keysFile && !llm.keysFile.startsWith("/")) {
      problems.push(`"llm.keysFile" must be an absolute path`);
    }
    if (!Array.isArray(l.providers) || l.providers.length === 0 || l.providers.some((p) => typeof p !== "string" || !p.trim())) {
      problems.push(`"llm.providers" must be a non-empty array of strings`);
    } else {
      llm.providers = (l.providers as string[]).map((p) => p.trim());
    }
    if (l.keyPolicy !== undefined) {
      if (typeof l.keyPolicy !== "object" || l.keyPolicy === null || Array.isArray(l.keyPolicy)) {
        problems.push(`"llm.keyPolicy" must be an object`);
      } else {
        const kp = l.keyPolicy as Record<string, unknown>;
        llm.keyPolicy.maxConcurrent = nonNegInt(
          kp, "maxConcurrent", llm.keyPolicy.maxConcurrent, problems, "llm.keyPolicy",
        );
        llm.keyPolicy.requestsPerMinute = nonNegInt(
          kp, "requestsPerMinute", llm.keyPolicy.requestsPerMinute, problems, "llm.keyPolicy",
        );
        llm.keyPolicy.tokensPerDay = nonNegInt(
          kp, "tokensPerDay", llm.keyPolicy.tokensPerDay, problems, "llm.keyPolicy",
        );
      }
    }
  }

  const hosts: InstanceHost[] = [];
  if (!Array.isArray(r.hosts) || r.hosts.length === 0) {
    problems.push(`"hosts" must be a non-empty array`);
  } else {
    r.hosts.forEach((h, i) => {
      if (typeof h !== "object" || h === null) {
        problems.push(`hosts[${i}] must be an object`);
        return;
      }
      const hh = h as Record<string, unknown>;
      const name = typeof hh.name === "string" ? hh.name.trim() : "";
      const role = typeof hh.role === "string" ? hh.role.trim() : "";
      const sshTarget = typeof hh.sshTarget === "string" ? hh.sshTarget.trim() : "";
      if (!name) problems.push(`hosts[${i}].name is required`);
      if (!HOST_ROLES.includes(role as HostRole)) {
        problems.push(`hosts[${i}].role must be one of ${HOST_ROLES.join(", ")}`);
      }
      if (!sshTarget) problems.push(`hosts[${i}].sshTarget is required`);
      if (name && sshTarget && HOST_ROLES.includes(role as HostRole)) {
        hosts.push({ name, role: role as HostRole, sshTarget });
      }
    });
  }

  // Cross-field checks once the hosts are known.
  const isLocal = (h: InstanceHost): boolean =>
    h.sshTarget.trim().toLowerCase() === "localhost";
  const remoteHosts = hosts.filter((h) => !isLocal(h));
  if (remoteHosts.length > 0 && !gatewayWgIp) {
    problems.push(
      `"gatewayWgIp" is required because ${remoteHosts
        .map((h) => h.name)
        .join(", ")} ${remoteHosts.length === 1 ? "is" : "are"} not local`,
    );
  }
  if (hosts.length > 0 && gatewayHost && !hosts.some((h) => h.name === gatewayHost)) {
    problems.push(`"gatewayHost" must name a host in "hosts" (got "${gatewayHost}")`);
  }
  for (const [key, platform] of [
    ["snikket", snikket],
    ["fluxer", fluxer],
  ] as const) {
    if (!platform) continue;
    if (hosts.length > 0 && !hosts.some((h) => h.name === platform.host)) {
      problems.push(`"${key}.host" must name a host in "hosts" (got "${platform.host}")`);
    } else if (gatewayHost && platform.host !== gatewayHost) {
      problems.push(
        `"${key}.host" must be the gateway host "${gatewayHost}" (got "${platform.host}"): ` +
          `its nginx vhost lives there`,
      );
    }
  }

  const runtimeRaw = (r.runtime ?? {}) as Record<string, unknown>;
  const port =
    runtimeRaw.port === undefined ? 3030 : typeof runtimeRaw.port === "number" ? runtimeRaw.port : NaN;
  const host =
    typeof runtimeRaw.host === "string" && runtimeRaw.host.trim() ? runtimeRaw.host.trim() : "127.0.0.1";
  if (!Number.isInteger(port) || port <= 0 || port > 65535) {
    problems.push(`"runtime.port" must be a valid port number`);
  }
  // Optional: serve /internal/auth on a unix socket (nginx only). An absolute
  // path short enough for sockaddr_un.
  const authSocket =
    typeof runtimeRaw.authSocket === "string" ? runtimeRaw.authSocket.trim() : "";
  if (authSocket) {
    if (!authSocket.startsWith("/")) {
      problems.push(`"runtime.authSocket" must be an absolute path`);
    } else if (Buffer.byteLength(authSocket) > 100) {
      problems.push(`"runtime.authSocket" is too long for a unix socket path`);
    }
  }

  if (problems.length > 0) {
    throw new Error(
      `instance config ${source} is incomplete:\n  - ${problems.join("\n  - ")}`,
    );
  }

  return {
    domain,
    cookieDomain,
    acmeEmail,
    sitesCert,
    docsSite,
    gatewayWgIp,
    gatewayHost,
    sshUser,
    ...(snikket ? { snikket } : {}),
    ...(fluxer ? { fluxer } : {}),
    llm,
    hosts,
    runtime: { port, host, authSocket },
    source,
  };
}

function load(): InstanceConfig {
  const source = resolveConfigPath();
  if (!existsSync(source)) {
    throw new Error(
      `instance config not found: ${source}\n` +
        `Set KUNGURU_INSTANCE to an existing deploy/instances/<name>.json, or KUNGURU_CONFIG to a path.`,
    );
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(source, "utf8"));
  } catch (err) {
    throw new Error(
      `instance config ${source} is not valid JSON: ${err instanceof Error ? err.message : String(err)}`,
    );
  }
  return validate(parsed, source);
}

// Loaded once at module import: any process that pulls in config (directly or via
// llm/inventory) validates before doing anything else.
export const config: InstanceConfig = load();

export function sshTargetForHost(name: string): string {
  return config.hosts.find((h) => h.name === name)?.sshTarget ?? name;
}
