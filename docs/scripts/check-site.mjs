#!/usr/bin/env node
/**
 * check-site.mjs
 *
 * Reads the built site (docs/dist) and fails on:
 *   - an internal link (href or src naming a path on the site) whose target
 *     the build did not write: a page, an asset or a Markdown copy;
 *   - a page llms.txt does not list, or whose Markdown copy is missing.
 *
 * Usage: node docs/scripts/check-site.mjs [dist-dir]
 */

import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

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
  for (const m of text.matchAll(/\s(?:href|src)="([^"]+)"/g)) {
    let url = m[1].replace(/&amp;/g, "&");
    if (/^(https?:|mailto:|data:|#|javascript:)/.test(url) || url.startsWith("//")) continue;
    if (!url.startsWith("/")) url = new URL(url, "https://site" + page).pathname;
    if (!exists(url)) bad.push(`broken link: ${page} -> ${m[1]}`);
  }
}

const llms = existsSync(join(DIST, "llms.txt")) ? readFileSync(join(DIST, "llms.txt"), "utf8") : "";
if (!llms) bad.push("llms.txt is missing from the build");
for (const src of walk(CONTENT, (f) => /\.mdx?$/.test(f))) {
  const slug = relative(CONTENT, src).replace(/\\/g, "/").replace(/\.mdx?$/, "");
  if (!llms.includes(`](/${slug}.md)`)) bad.push(`llms.txt does not list ${slug}`);
  if (!existsSync(join(DIST, `${slug}.md`))) bad.push(`no Markdown copy of ${slug}`);
  if (!exists(slug === "index" ? "/" : `/${slug}/`)) bad.push(`the build wrote no page for ${slug}`);
}

for (const b of bad) console.log(b);
if (bad.length) {
  console.log(`check-site: ${bad.length} problem(s) in the built site`);
  process.exit(1);
}
console.log("check-site: OK (every internal link resolves; llms.txt lists every page)");
