import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

// server/config.ts loads and validates the instance JSON at module import
// time, so each case is exercised in a fresh subprocess pointed at a temp
// fixture with KUNGURU_CONFIG. The fixture is self-contained (not a tracked
// deploy/instances/*.json) so editing a real instance cannot break the suite.
const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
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
};

const PRINT_CONFIG =
  'import {config} from "./server/config.ts";' +
  "console.log(JSON.stringify({snikket:config.snikket??null,fluxer:config.fluxer??null}))";

interface LoadResult {
  status: number | null;
  stdout: string;
  stderr: string;
}

function loadWith(mutate: (cfg: Record<string, unknown>) => void): LoadResult {
  const dir = mkdtempSync(join(tmpdir(), "kunguru-config-test-"));
  try {
    const cfg = structuredClone(BASE);
    mutate(cfg);
    const path = join(dir, "instance.json");
    writeFileSync(path, JSON.stringify(cfg));
    const env: NodeJS.ProcessEnv = { ...process.env, KUNGURU_CONFIG: path };
    delete env.KUNGURU_INSTANCE;
    const res = spawnSync(process.execPath, ["--import", "tsx", "-e", PRINT_CONFIG], {
      cwd: REPO_ROOT,
      env,
      encoding: "utf8",
    });
    return { status: res.status, stdout: res.stdout, stderr: res.stderr };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test("a config with neither platform block loads with both disabled", () => {
  const r = loadWith((cfg) => {
    delete cfg.snikket;
    delete cfg.fluxer;
  });
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(JSON.parse(r.stdout.trim()), { snikket: null, fluxer: null });
});

test("a valid snikket block loads", () => {
  const r = loadWith((cfg) => {
    cfg.snikket = { host: "gw", domain: "chat.example.net" };
    delete cfg.fluxer;
  });
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(JSON.parse(r.stdout.trim()), {
    snikket: { host: "gw", domain: "chat.example.net" },
    fluxer: null,
  });
});

test("a valid fluxer block loads alongside snikket", () => {
  const r = loadWith((cfg) => {
    cfg.snikket = { host: "gw", domain: "chat.example.net" };
    cfg.fluxer = { host: "gw", domain: "fluxer.example.net" };
  });
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(JSON.parse(r.stdout.trim()), {
    snikket: { host: "gw", domain: "chat.example.net" },
    fluxer: { host: "gw", domain: "fluxer.example.net" },
  });
});

test("the legacy flat snikketHost/xmppDomain keys are refused", () => {
  const r = loadWith((cfg) => {
    delete cfg.snikket;
    delete cfg.fluxer;
    cfg.snikketHost = "gw";
    cfg.xmppDomain = "chat.example.net";
  });
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /snikketHost/);
  assert.match(r.stderr, /"snikket" block/);
});

test("a platform block must be an object with both host and domain", () => {
  for (const bad of [{}, null, "gw", { host: "gw" }, { domain: "chat.example.net" }]) {
    const r = loadWith((cfg) => {
      cfg.snikket = bad;
    });
    assert.notEqual(r.status, 0, `expected failure for ${JSON.stringify(bad)}`);
    assert.match(r.stderr, /snikket/);
  }
});

test("a platform host must name a host in hosts", () => {
  const r = loadWith((cfg) => {
    cfg.snikket = { host: "nope", domain: "chat.example.net" };
  });
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /"snikket\.host" must name a host in "hosts"/);
});

test("a platform host must be the gateway host", () => {
  const r = loadWith((cfg) => {
    cfg.fluxer = { host: "host2", domain: "fluxer.example.net" };
  });
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /"fluxer\.host" must be the gateway host "gw"/);
});
