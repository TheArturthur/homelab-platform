#!/usr/bin/env bun
/**
 * export.ts — snapshot Paperclip agent definitions into git-friendly files.
 *
 *   bun /srv/infra/paperclip/export.ts                # config only (runs as the ops user, read-only CLI)
 *   sudo $(command -v bun) /srv/infra/paperclip/export.ts --instructions
 *       # copies each agent's instructions/ (needs root to read the agent runtime directory); reads the agents/
 *       # files written by the first command, so it never calls Paperclip as root
 *
 * Writes agents/<slug>.json (stable key order, runtime state stripped) and, with --instructions,
 * instructions/<slug>/ copied from the agent's instructionsRootPath. Read-only against Paperclip:
 * it only calls `agent list`. Secrets are references (secretId) in Paperclip, never values; the
 * export refuses to write if a value looks like a raw credential.
 */
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const COMPANY = process.env.PAPERCLIP_COMPANY_ID ?? "";
const OUT = import.meta.dir;
const CLI = process.env.PC_CLI ?? "pc-read";
if (!COMPANY && !process.argv.includes("--instructions")) { console.error("set PAPERCLIP_COMPANY_ID"); process.exit(1); }

// Runtime state: changes on every heartbeat, would make every export a diff.
const VOLATILE = new Set([
  "status", "lifecycleState", "lifecycleHolds", "lifecycleVersion", "lifecycleError",
  "spendMonthUtc", "spentMonthlyCents", "pauseReason", "pausedAt", "errorReason",
  "lastHeartbeatAt", "updatedAt", "orgChainHealth",
]);

type Agent = Record<string, unknown> & { id: string; name: string; adapterConfig?: Record<string, unknown> };

const sorted = (v: unknown): unknown =>
  Array.isArray(v) ? v.map(sorted)
  : v && typeof v === "object" ? Object.fromEntries(Object.keys(v as object).sort().map((k) => [k, sorted((v as Record<string, unknown>)[k])]))
  : v;

const slug = (s: string) => s.toLowerCase().normalize("NFD").replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "");

function looksSecret(v: unknown, path = ""): string[] {
  if (typeof v === "string") return /^(sk-|ghp_|github_pat_|xox[abp]-|eyJ)/.test(v) ? [path] : [];
  if (v && typeof v === "object") return Object.entries(v).flatMap(([k, x]) => looksSecret(x, `${path}.${k}`));
  return [];
}

if (process.argv.includes("--instructions")) { copyInstructions(); process.exit(0); }

const raw = execFileSync(CLI, ["agent", "list", "-C", COMPANY, "--json"], { encoding: "utf8", env: process.env });
const agents = JSON.parse(raw) as Agent[];

const leaks = agents.flatMap((a) => looksSecret(a, a.name));
if (leaks.length) { console.error(`refusing to export: credential-shaped values at ${leaks.join(", ")}`); process.exit(1); }

const dir = join(OUT, "agents");
rmSync(dir, { recursive: true, force: true });
mkdirSync(dir, { recursive: true });
for (const a of agents) {
  const clean = Object.fromEntries(Object.entries(a).filter(([k]) => !VOLATILE.has(k)));
  writeFileSync(join(dir, `${slug(a.name)}.json`), JSON.stringify(sorted(clean), null, 2) + "\n");
}
console.log(`agents: ${agents.length} → ${dir}`);

function copyInstructions() {
  const agents = readdirSync(join(OUT, "agents")).filter((f) => f.endsWith(".json"))
    .map((f) => JSON.parse(readFileSync(join(OUT, "agents", f), "utf8")) as Agent);
  const idir = join(OUT, "instructions");
  let copied = 0;
  for (const a of agents) {
    const src = a.adapterConfig?.instructionsRootPath as string | undefined;
    if (!src || !existsSync(src)) continue;
    const dst = join(idir, slug(a.name));
    rmSync(dst, { recursive: true, force: true });
    cpSync(src, dst, { recursive: true });
    copied += readdirSync(dst).length > 0 ? 1 : 0;
  }
  // Hand the copies back to the invoking user so git (as the ops user) owns them.
  const uid = Number(process.env.SUDO_UID), gid = Number(process.env.SUDO_GID);
  if (uid) execFileSync("chown", ["-R", `${uid}:${gid}`, idir]);
  console.log(`instructions: ${copied} agents → ${idir}`);
}
