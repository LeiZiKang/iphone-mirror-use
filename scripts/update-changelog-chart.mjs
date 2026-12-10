#!/usr/bin/env node
/**
 * Generate the Update Cadence SVG chart (for GitHub README) and JSON data
 * (for docs/index.html interactive chart) directly from `git log` and `CHANGELOG.md`.
 *
 * Zero dependencies. Run from anywhere inside the repository:
 *   node scripts/update-changelog-chart.mjs
 */
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const outSvg = path.join(root, "assets", "changelog-activity.svg");
const outJson = path.join(root, "docs", "changelog-activity.json");

function readGitDates() {
  const raw = execFileSync("git", ["-C", root, "log", "--format=%ad", "--date=short"], {
    encoding: "utf8",
  }).trim();
  if (!raw) return [];
  return raw.split(/\r?\n/).filter(Boolean);
}

function readMilestones() {
  const map = new Map();
  const clPath = path.join(root, "CHANGELOG.md");
  if (!fs.existsSync(clPath)) return map;
  const text = fs.readFileSync(clPath, "utf8");
  for (const line of text.split(/\r?\n/)) {
    const m = line.match(/^## \[([^\]]+)\]\s*[—–-]\s*(\d{4}-\d{2}-\d{2})/);
    if (m) {
      const label = m[1].startsWith("v") ? m[1] : `v${m[1]}`;
      map.set(m[2], map.has(m[2]) ? `${map.get(m[2])} / ${label}` : label);
    }
  }
  return map;
}

function addDays(ymd, delta) {
  const [y, m, d] = ymd.split("-").map(Number);
  const dt = new Date(Date.UTC(y, m - 1, d + delta));
  return dt.toISOString().slice(0, 10);
}

function diffDays(a, b) {
  const da = Date.parse(`${a}T00:00:00Z`);
  const db = Date.parse(`${b}T00:00:00Z`);
  return Math.round((db - da) / 86_400_000);
}

const dates = readGitDates();
if (dates.length === 0) {
  console.error("No git commits found.");
  process.exit(1);
}

const counts = new Map();
for (const d of dates) counts.set(d, (counts.get(d) || 0) + 1);

const sortedUnique = Array.from(counts.keys()).sort();
const firstDate = sortedUnique[0];
const latestDate = sortedUnique[sortedUnique.length - 1];
const totalCommits = dates.length;
const activeDays = sortedUnique.length;
const milestones = readMilestones();

// Show at least 14 days and at most 30 days ending at latestDate.
const span = diffDays(firstDate, latestDate) + 1;
const windowDays = Math.max(14, Math.min(30, span));
const startDate = span >= windowDays ? addDays(latestDate, -(windowDays - 1)) : firstDate;

let cumulativeBefore = 0;
for (const [d, c] of counts.entries()) {
  if (d < startDate) cumulativeBefore += c;
}

const days = [];
let running = cumulativeBefore;
for (let i = 0; i < windowDays; i++) {
  const date = addDays(startDate, i);
  const commits = counts.get(date) || 0;
  running += commits;
  const entry = { date, commits, cumulative: running };
  if (milestones.has(date)) entry.milestone = milestones.get(date);
  days.push(entry);
}

// Render crisp self-contained SVG card (readable in both GitHub Light & Dark modes).
const W = 840;
const H = 248;
const padL = 46;
const padR = 26;
const padT = 68;
const padB = 42;
const plotW = W - padL - padR;
const plotH = H - padT - padB;
const maxBar = Math.max(1, ...days.map((d) => d.commits));
const maxCum = Math.max(1, ...days.map((d) => d.cumulative));
const stepX = plotW / days.length;
const barW = Math.max(8, Math.min(28, stepX * 0.54));

const gridLines = [0, 0.5, 1].map((t) => {
  const y = (padT + plotH * (1 - t)).toFixed(1);
  const val = Math.round(maxBar * t);
  return `  <line x1="${padL}" y1="${y}" x2="${W - padR}" y2="${y}" stroke="#232234" stroke-dasharray="${t === 0 ? "" : "3 4"}" stroke-width="1"/>
  <text x="${padL - 10}" y="${Number(y) + 4}" text-anchor="end" fill="#6f6d88" font-size="10.5" font-family="ui-monospace,SFMono-Regular,Menlo,monospace">${val}</text>`;
}).join("\n");

const cumPoints = days.map((d, i) => {
  const cx = padL + stepX * (i + 0.5);
  const cy = padT + plotH * (1 - d.cumulative / maxCum);
  return `${cx.toFixed(1)},${cy.toFixed(1)}`;
}).join(" ");

const barsSvg = days.map((d, i) => {
  const cx = padL + stepX * (i + 0.5);
  const x = cx - barW / 2;
  const h = d.commits > 0 ? Math.max(6, (d.commits / maxBar) * plotH) : 2;
  const y = padT + plotH - h;
  const fill = d.commits > 0 ? "url(#barGrad)" : "#1c1c2a";
  const countLabel = d.commits > 0
    ? `\n  <text x="${cx.toFixed(1)}" y="${(y - 6).toFixed(1)}" text-anchor="middle" fill="#e4dcff" font-size="10.5" font-weight="600" font-family="ui-monospace,SFMono-Regular,Menlo,monospace">${d.commits}</text>`
    : "";
  const showDate = i === 0 || i === days.length - 1 || d.commits > 0 || i % Math.ceil(days.length / 6) === 0;
  const dateLabel = showDate
    ? `\n  <text x="${cx.toFixed(1)}" y="${H - 16}" text-anchor="middle" fill="${d.commits > 0 ? "#b8b4d2" : "#66647e"}" font-size="10" font-family="ui-monospace,SFMono-Regular,Menlo,monospace">${d.date.slice(5)}</text>`
    : "";
  const milestoneDot = d.milestone
    ? `\n  <circle cx="${cx.toFixed(1)}" cy="${(padT + plotH * (1 - d.cumulative / maxCum)).toFixed(1)}" r="4" fill="#0d0e16" stroke="#c4b5fd" stroke-width="2"/>`
    : "";
  return `  <rect x="${x.toFixed(1)}" y="${y.toFixed(1)}" width="${barW.toFixed(1)}" height="${h.toFixed(1)}" rx="4" fill="${fill}"/>${countLabel}${dateLabel}${milestoneDot}`;
}).join("\n");

const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}" viewBox="0 0 ${W} ${H}" role="img" aria-label="iphone-mirror-use update cadence: ${totalCommits} commits across ${activeDays} active days">
  <defs>
    <linearGradient id="barGrad" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#b392ff"/>
      <stop offset="100%" stop-color="#6b52ff"/>
    </linearGradient>
    <linearGradient id="bgGlow" x1="0" y1="0" x2="1" y2="0">
      <stop offset="0%" stop-color="#141322"/>
      <stop offset="50%" stop-color="#0f0f19"/>
      <stop offset="100%" stop-color="#131220"/>
    </linearGradient>
  </defs>
  <rect x="0.5" y="0.5" width="${W - 1}" height="${H - 1}" rx="14" fill="url(#bgGlow)" stroke="#26253a"/>
  <text x="24" y="30" fill="#f4f3fa" font-size="14" font-weight="650" font-family="-apple-system,BlinkMacSystemFont,Segoe UI,Helvetica,Arial,sans-serif">Update Cadence</text>
  <text x="24" y="47" fill="#8e8ca8" font-size="11.5" font-family="-apple-system,BlinkMacSystemFont,Segoe UI,Helvetica,Arial,sans-serif">Daily commits (bars) &amp; cumulative progress (line) · ${startDate} → ${latestDate}</text>
  <text x="${W - 24}" y="30" text-anchor="end" fill="#d8ceff" font-size="12" font-weight="600" font-family="ui-monospace,SFMono-Regular,Menlo,monospace">${totalCommits} commits · ${activeDays} active days</text>
  <text x="${W - 24}" y="47" text-anchor="end" fill="#7c7a96" font-size="11" font-family="ui-monospace,SFMono-Regular,Menlo,monospace">latest ${latestDate}</text>
${gridLines}
  <polyline fill="none" stroke="#8b74ff" stroke-opacity="0.55" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" points="${cumPoints}"/>
${barsSvg}
</svg>
`;

fs.mkdirSync(path.dirname(outSvg), { recursive: true });
fs.writeFileSync(outSvg, svg, "utf8");

if (fs.existsSync(path.dirname(outJson))) {
  const payload = {
    generatedAt: new Date().toISOString().slice(0, 10),
    startDate,
    latestDate,
    totalCommits,
    activeDays,
    windowDays,
    days,
  };
  fs.writeFileSync(outJson, JSON.stringify(payload, null, 2) + "\n", "utf8");
}

console.log(`Generated ${path.relative(root, outSvg)} & ${path.relative(root, outJson)} (${totalCommits} commits across ${activeDays} active days).`);
