import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

// server/config.ts loads and validates the instance JSON at module import
// time, so each case is exercised in a fresh subprocess pointed at a temp
// fixture with KUNGURU_CONFIG.
const REPO_ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const BASE = JSON.parse(
  readFileSync(join(REPO_ROOT, "deploy", "instances", "kunguru.net.json"), "utf8"),
) as Record<string, unknown>;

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
    cfg.snikket = { host: "drongo", domain: "chat.kunguru.net" };
    delete cfg.fluxer;
  });
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(JSON.parse(r.stdout.trim()), {
    snikket: { host: "drongo", domain: "chat.kunguru.net" },
    fluxer: null,
  });
});

test("a valid fluxer block loads alongside snikket", () => {
  const r = loadWith((cfg) => {
    cfg.snikket = { host: "drongo", domain: "chat.kunguru.net" };
    cfg.fluxer = { host: "drongo", domain: "fluxer.kunguru.net" };
  });
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(JSON.parse(r.stdout.trim()), {
    snikket: { host: "drongo", domain: "chat.kunguru.net" },
    fluxer: { host: "drongo", domain: "fluxer.kunguru.net" },
  });
});

test("the legacy flat snikketHost/xmppDomain keys are refused", () => {
  const r = loadWith((cfg) => {
    delete cfg.snikket;
    delete cfg.fluxer;
    cfg.snikketHost = "drongo";
    cfg.xmppDomain = "chat.kunguru.net";
  });
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /snikketHost/);
  assert.match(r.stderr, /"snikket" block/);
});

test("a platform block must be an object with both host and domain", () => {
  for (const bad of [{}, null, "drongo", { host: "drongo" }, { domain: "chat.x" }]) {
    const r = loadWith((cfg) => {
      cfg.snikket = bad;
    });
    assert.notEqual(r.status, 0, `expected failure for ${JSON.stringify(bad)}`);
    assert.match(r.stderr, /snikket/);
  }
});

test("a platform host must name a host in hosts", () => {
  const r = loadWith((cfg) => {
    cfg.snikket = { host: "nope", domain: "chat.kunguru.net" };
  });
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /"snikket\.host" must name a host in "hosts"/);
});

test("a platform host must be the gateway host", () => {
  const r = loadWith((cfg) => {
    cfg.fluxer = { host: "swan", domain: "fluxer.kunguru.net" };
  });
  assert.notEqual(r.status, 0);
  assert.match(r.stderr, /"fluxer\.host" must be the gateway host "drongo"/);
});
