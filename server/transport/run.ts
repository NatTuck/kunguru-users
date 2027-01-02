import { spawn } from "node:child_process";

export interface RunRemoteOptions {
  sshUser: string;
  sshTarget: string;
  script: string;
  env?: Record<string, string>;
  /**
   * Shell text prepended to the script (e.g. a shared library from
   * scripts/lib/), mirroring what scripts/bootstrap/bootstrap.sh's run_remote
   * does with lib/common.sh. The scripts that need it are run by the app, not
   * the bootstrap, so the caller reads and passes the library here.
   */
  prelude?: string;
  timeoutMs?: number;
}

export interface RunRemoteResult {
  exitCode: number | null;
  output: string;
  timedOut: boolean;
}

function shq(value: string): string {
  return `'${value.replace(/'/g, `'\\''`)}'`;
}

// A host whose ssh target is `localhost` is the machine the app itself runs on.
// There is no point (and no dependency) in ssh-ing to it: run the script
// directly as root with a clean environment. Same stdin/exit-code contract.
const SAFE_PATH =
  "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

export function isLocalTarget(sshTarget: string): boolean {
  return sshTarget.trim().toLowerCase() === "localhost";
}

export interface RemoteCommand {
  cmd: string;
  args: string[];
  local: boolean;
}

/** The command that runs a script as root on `sshTarget`. */
export function remoteCommand(sshTarget: string, sshUser: string): RemoteCommand {
  if (isLocalTarget(sshTarget)) {
    // env -i keeps the app's environment (and its secrets) out of the script;
    // the script's own variables arrive on stdin, as over ssh.
    return {
      cmd: "sudo",
      args: ["-n", "env", "-i", `PATH=${SAFE_PATH}`, "bash", "-s"],
      local: true,
    };
  }
  return {
    cmd: "ssh",
    args: [
      "-o",
      "BatchMode=yes",
      "-o",
      "ConnectTimeout=10",
      `${sshUser}@${sshTarget}`,
      "sudo",
      "-n",
      "bash",
      "-s",
    ],
    local: false,
  };
}

/**
 * Runs a script on a remote host as root: feeds the script (plus exported env
 * vars) to `ssh <user>@<target> 'sudo -n bash -s'`, streaming stdout/stderr
 * into a single captured log. Env vars travel only in the script stdin stream
 * (never argv and never logged), so secrets may be passed this way.
 */
export function runRemote(opts: RunRemoteOptions): Promise<RunRemoteResult> {
  const {
    sshUser,
    sshTarget,
    script,
    env = {},
    prelude,
    timeoutMs = 120_000,
  } = opts;

  const { cmd, args } = remoteCommand(sshTarget, sshUser);
  return new Promise((resolve) => {
    const child = spawn(cmd, args, {
      stdio: ["pipe", "pipe", "pipe"],
      detached: true,
    });

    const chunks: Buffer[] = [];
    let timedOut = false;

    const timer = setTimeout(() => {
      timedOut = true;
      try {
        process.kill(-(child.pid as number), "SIGKILL");
      } catch {
        /* already gone */
      }
    }, timeoutMs);

    child.stdout.on("data", (d: Buffer) => chunks.push(d));
    child.stderr.on("data", (d: Buffer) => chunks.push(d));

    child.on("error", (err) => {
      clearTimeout(timer);
      resolve({
        exitCode: null,
        output: Buffer.concat(chunks).toString("utf8") + `\nssh error: ${err.message}`,
        timedOut,
      });
    });

    child.on("close", (code) => {
      clearTimeout(timer);
      resolve({
        exitCode: code,
        output: Buffer.concat(chunks).toString("utf8"),
        timedOut,
      });
    });

    // Feed env + (optional prelude library) + script on stdin.
    const input = buildRemotePayload({ env, prelude, script });
    child.stdin.write(input);
    child.stdin.end();
  });
}

/**
 * The stdin payload for a remote script run: exported env assignments, then
 * the optional prelude library (e.g. scripts/lib/git-checkout.sh), then the
 * script itself — in that order, so the script can call the library's
 * functions and read its env. Every part is terminated with a newline, so a
 * prelude that does not end with one can never merge into the script's first
 * line.
 */
export function buildRemotePayload(opts: {
  env?: Record<string, string>;
  prelude?: string;
  script: string;
}): string {
  const parts: string[] = [];
  for (const [k, v] of Object.entries(opts.env ?? {})) {
    parts.push(`export ${k}=${shq(v)}\n`);
  }
  if (opts.prelude) {
    parts.push(opts.prelude.endsWith("\n") ? opts.prelude : `${opts.prelude}\n`);
  }
  parts.push(opts.script);
  return parts.join("");
}
