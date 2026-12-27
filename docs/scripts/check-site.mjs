#!/usr/bin/env node
/**
 * check-site.mjs
 *
 * Reads the built site (docs/dist) and fails on:
 *   - an internal link (href or src naming a path on the site) whose target
 *     the build did not write: a page, an asset or a Markdown copy;
 *   - an internal link without the site's base path (scripts/site.mjs) in
 *     front: served below that path, it would name a page of another site;
 *   - a page llms.txt does not list, or whose Markdown copy is missing;
 *   - a page, or llms.txt, without the line that names the latest release;
 *   - a What's New page, or its Markdown copy, without a release or an entry
 *     that CHANGELOG.md has, or with a line that names an entry's tests.
 *
 * Usage: node docs/scripts/check-site.mjs [dist-dir]
 */

import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { MARKER, latestRelease, releaseLine, sections } from "./changelog.mjs";
import { BASE } from "./site.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const DIST = resolve(process.argv[2] || resolve(HERE, "../dist"));
const CONTENT = resolve(HERE, "../src/content/docs");

function walk(dir, keep) {
  return readdirSync(dir).flatMap((f) => {
    const p = join(dir, f);
    return statSync(p).isDirectory() ? walk(p, keep) : keep(f) ? [p] : [];
  });
}

const bad = [];
const release = releaseLine(latestRelease());
const notice = new RegExp(`<div class="sl-banner"[^>]*>${release.replaceAll(".", "\\.")} <a `);
function exists(urlPath) {
  const p = decodeURIComponent(urlPath.split(/[?#]/)[0]);
  if (p === "" ) return true;
  const full = join(DIST, p);
  if (p.endsWith("/")) return existsSync(join(full, "index.html"));
  return existsSync(full) || existsSync(join(full, "index.html")) || existsSync(full + ".html");
}

for (const html of walk(DIST, (f) => f.endsWith(".html"))) {
  const page = "/" + relative(DIST, html).replace(/\\/g, "/");
  const text = readFileSync(html, "utf8");
  if (!notice.test(text)) bad.push(`no line saying "${release}": ${page}`);
  for (const m of text.matchAll(/\s(?:href|src)="([^"]+)"/g)) {
    let url = m[1].replace(/&amp;/g, "&");
    if (/^(https?:|mailto:|data:|#|javascript:)/.test(url) || url.startsWith("//")) continue;
    if (!url.startsWith("/")) url = new URL(url, "https://site" + page).pathname;
    if (url !== BASE && !url.startsWith(BASE + "/")) {
      bad.push(`link without the base ${BASE}: ${page} -> ${m[1]}`);
      continue;
    }
    if (!exists(url.slice(BASE.length) || "/")) bad.push(`broken link: ${page} -> ${m[1]}`);
  }
}

const llms = existsSync(join(DIST, "llms.txt")) ? readFileSync(join(DIST, "llms.txt"), "utf8") : "";
if (!llms) bad.push("llms.txt is missing from the build");
else if (!llms.includes(`\n${release} `)) bad.push(`llms.txt does not say "${release}"`);
for (const src of walk(CONTENT, (f) => /\.mdx?$/.test(f))) {
  const slug = relative(CONTENT, src).replace(/\\/g, "/").replace(/\.mdx?$/, "");
  if (!llms.includes(`](${BASE}/${slug}.md)`)) bad.push(`llms.txt does not list ${slug}`);
  if (!existsSync(join(DIST, `${slug}.md`))) bad.push(`no Markdown copy of ${slug}`);
  if (!exists(slug === "index" ? "/" : `/${slug}/`)) bad.push(`the build wrote no page for ${slug}`);
}

// The What's New page holds each heading and each entry's opening words,
// its bold lead.  Both files are compared as plain words: without tags,
// Markdown's marks, line breaks and curly quotes.
const words = (s) =>
  s
    .replace(/\]\([^)\s]*\)/g, "]")
    .replace(/&#x26;|&#38;|&amp;/g, "&")
    .replace(/[‘’]/g, "'")
    .replace(/[“”]|&quot;|&#34;/g, '"')
    .replace(/&lt;|&#x3C;/g, "<")
    .replace(/&gt;|&#x3E;/g, ">")
    .replace(/[*`[\]]/g, "")
    .replace(/\s+/g, " ");
const page = "getting-started/whats-new";
const news = [`${page}/index.html`, `${page}.md`].map((file) => {
  const raw = existsSync(join(DIST, file)) ? readFileSync(join(DIST, file), "utf8") : "";
  const text = file.endsWith(".html") ? raw.replace(/<script[\s\S]*?<\/script>|<[^>]*>/g, "") : raw;
  return { file, text: words(text) };
});
let entries = 0;
let breaking = 0;
for (const { version, date, body } of sections()) {
  if (!version && !body) continue;
  const leads = [...body.matchAll(/^- \*\*([\s\S]*?)\*\*/gm)].map((m) => m[1]);
  entries += leads.length;
  const heading = version ? `${version} (${date})` : "Not released yet";
  breaking += body.split("**Breaking:**").length - 1;
  for (const { file, text } of news) {
    for (const e of [heading, ...leads]) if (!text.includes(words(e))) bad.push(`${file} lacks "${words(e)}" of CHANGELOG.md`);
  }
}
if (!entries) bad.push("no entry of CHANGELOG.md was read, so the What's New page was not checked");
for (const { file, text } of news) {
  const shown = text.split("Breaking:").length - 1;
  if (shown !== breaking) bad.push(`${file} holds ${shown} Breaking lines, and CHANGELOG.md ${breaking}`);
  for (const left of [MARKER, "Test:"]) if (text.includes(left)) bad.push(`${file} holds "${left}"`);
}

// The Markdown copies and llms.txt are read by programs that follow their
// links as written: a link from the root must carry the base there too.
for (const md of [...walk(DIST, (f) => f.endsWith(".md")), join(DIST, "llms.txt")]) {
  if (!existsSync(md)) continue;
  let fenced = false;
  for (const line of readFileSync(md, "utf8").split("\n")) {
    if (/^\s*```/.test(line)) fenced = !fenced;
    if (fenced) continue;
    for (const m of line.matchAll(/\]\((\/[^)\s]*)\)/g)) {
      const url = m[1];
      if (url.startsWith("//")) continue;
      const where = "/" + relative(DIST, md).replace(/\\/g, "/");
      if (url !== BASE && !url.startsWith(BASE + "/")) bad.push(`link without the base ${BASE}: ${where} -> ${url}`);
      else if (!exists(url.slice(BASE.length) || "/")) bad.push(`broken link: ${where} -> ${url}`);
    }
  }
}

for (const b of bad) console.log(b);
if (bad.length) {
  console.log(`check-site: ${bad.length} problem(s) in the built site`);
  process.exit(1);
}
console.log("check-site: OK (every internal link resolves; llms.txt lists every page; each names the latest release; What's New holds the changelog)");
