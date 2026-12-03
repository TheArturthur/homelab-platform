#!/usr/bin/env bun
// Weekly Diun digest: drains the queue that Diun's "script" notifier fills and sends ONE
// ntfy notification listing every image that has a new release.
// Triggered by diun-digest.timer. If sending fails the queue is kept for the next run.
import { $ } from "bun";

const endpoint = process.env.NTFY_ENDPOINT ?? "https://ntfy.example.com";
const topic = process.env.NTFY_TOPIC ?? "container-updates";
const token = process.env.NTFY_TOKEN;
const container = process.env.DIUN_CONTAINER ?? "diun";

const QUEUE = "/data/digest-queue.txt";
const SENDING = "/data/digest-sending.txt";
const MAX_BYTES = 3800; // ntfy truncates messages at 4096 bytes

// mv is atomic: anything Diun writes while we send lands in a fresh queue.
const drain = `if [ -f ${QUEUE} ]; then mv ${QUEUE} ${QUEUE}.tmp && cat ${QUEUE}.tmp >> ${SENDING} && rm ${QUEUE}.tmp; fi; cat ${SENDING} 2>/dev/null || true`;
const raw = await $`docker exec ${container} sh -c ${drain}`.text();

const latest = new Map<string, { repo: string; tag: string; link: string }>();
for (const line of raw.split("\n")) {
  const [image, link = ""] = line.trim().split("\t");
  if (!image) continue;
  const at = image.lastIndexOf(":");
  const repo = image.slice(0, at).replace(/^docker\.io\/(library\/)?/, "");
  const tag = image.slice(at + 1);
  latest.set(repo, { repo, tag, link }); // the last line for each repo wins
}

const items = [...latest.values()].sort((a, b) => a.repo.localeCompare(b.repo));
let title: string;
let message: string;
if (items.length === 0) {
  title = "Diun: no new versions this week";
  message = "None of the watched images published a new x.y.z release.";
} else {
  title = `Diun: ${items.length} ${items.length === 1 ? "image with a new version" : "images with new versions"}`;
  const lines: string[] = [];
  let size = 0;
  for (const [i, it] of items.entries()) {
    const l = `• ${it.repo} → ${it.tag}`;
    if (size + l.length + 1 > MAX_BYTES) {
      lines.push(`… and ${items.length - i} more`);
      break;
    }
    lines.push(l);
    size += l.length + 1;
  }
  message = lines.join("\n");
}

const res = await fetch(endpoint, {
  method: "POST",
  headers: {
    "Content-Type": "application/json",
    ...(token ? { Authorization: `Bearer ${token}` } : {}),
  },
  body: JSON.stringify({
    topic,
    title,
    message,
    priority: items.length ? 3 : 2,
    tags: ["whale"],
    icon: "https://raw.githubusercontent.com/crazy-max/diun/master/.res/diun.png",
  }),
  signal: AbortSignal.timeout(30_000),
});
if (!res.ok) {
  console.error(`ntfy responded ${res.status}: ${await res.text()}`);
  process.exit(1);
}

await $`docker exec ${container} rm -f ${SENDING}`;
console.log(`Sent: ${title}`);
