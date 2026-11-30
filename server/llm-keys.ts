import { createHash, randomBytes } from "node:crypto";

// Pure helpers for the Olla LLM gateway: key tokens/hashes, the YAML entry
// text written to the gateway's keys file, and the model-catalog mapping.
// Kept free of config/db imports so they can be unit-tested directly.

/** Marker that identifies the entries this app owns in the keys file. */
export const MANAGED_NOTE = "kunguru-users";

export interface LlmKeyEntry {
  name: string;
  hash: string;
  allowedModels: string[];
  allowedProviders: string[];
  maxConcurrent: number;
  requestsPerMinute: number;
  tokensPerDay: number;
}

export interface CatalogModel {
  /** Model id as the gateway routes it (Olla's native model name). */
  id: string;
  /** Endpoint name serving the model ("" when the gateway does not say). */
  provider: string;
}

/** A fresh bearer token for a tenant key (32 random bytes, base64url). */
export function mintKeyToken(): string {
  return randomBytes(32).toString("base64url");
}

/** The keys file stores only the lowercase hex sha256 of the token. */
export function hashKey(token: string): string {
  return createHash("sha256").update(token).digest("hex");
}

function yamlString(value: string): string {
  // Names/providers are validated upstream, but quote defensively so a value
  // can never change the document structure.
  return JSON.stringify(value);
}

function yamlList(values: string[]): string {
  return `[${values.map(yamlString).join(", ")}]`;
}

/**
 * One `users:` list item for the keys file. The indentation and `note` marker
 * are what `scripts/llm/ensure-keys.sh` uses to tell app entries from operator
 * entries it must preserve.
 */
export function renderKeyEntry(entry: LlmKeyEntry): string {
  return [
    `  - name: ${yamlString(entry.name)}`,
    `    key_sha256: ${entry.hash}`,
    `    allowed_models: ${yamlList(entry.allowedModels)}`,
    `    allowed_providers: ${yamlList(entry.allowedProviders)}`,
    `    max_concurrent: ${entry.maxConcurrent}`,
    `    requests_per_minute: ${entry.requestsPerMinute}`,
    `    tokens_per_day: ${entry.tokensPerDay}`,
    `    note: ${yamlString(MANAGED_NOTE)}`,
    "",
  ].join("\n");
}

interface OllaModel {
  id?: unknown;
  olla?: {
    availability?: { endpoint?: unknown }[];
  };
}

/**
 * Maps Olla's `/olla/models` listing to the catalog the app shows. Olla lists
 * native model ids (not `provider/name`); the provider is the first endpoint
 * that advertises the model.
 */
export function parseOllaModels(body: unknown): CatalogModel[] {
  const data = (body as { data?: unknown })?.data;
  if (!Array.isArray(data)) return [];
  const out: CatalogModel[] = [];
  const seen = new Set<string>();
  for (const raw of data as OllaModel[]) {
    const id = typeof raw?.id === "string" ? raw.id.trim() : "";
    if (!id || seen.has(id)) continue;
    const endpoint = raw?.olla?.availability?.find(
      (a) => typeof a?.endpoint === "string" && a.endpoint.trim(),
    )?.endpoint;
    seen.add(id);
    out.push({ id, provider: typeof endpoint === "string" ? endpoint : "" });
  }
  return out;
}
