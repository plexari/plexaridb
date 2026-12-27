#!/usr/bin/env node
/**
 * llms.mjs
 *
 * Writes the site's plain-text entry points for AI agents into the built
 * site (run after `astro build`, as npm's postbuild):
 *
 *   dist/llms.txt      the site's index: one line a page, by sidebar section,
 *                      each with the page's description and a link to its
 *                      Markdown copy (the llms.txt convention)
 *   dist/<page>.md     a Markdown copy of every page, the %%stats%% tokens
 *                      filled in as the HTML has them and MDX components
 *                      reduced to text
 *
 * Usage: node docs/scripts/llms.mjs [dist-dir]
 */

import { mkdirSync, readFileSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { MARKER, changelogMarkdown, latestRelease } from "./changelog.mjs";
import { BASE, withBase } from "./site.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const CONTENT = resolve(HERE, "../src/content/docs");
const STATS = JSON.parse(readFileSync(resolve(HERE, "../src/data/stats.json"), "utf8"));
const DIST = resolve(process.argv[2] || resolve(HERE, "../dist"));

// The sidebar's sections, in its order (astro.config.mjs).
const SECTIONS = [
  ["getting-started", "Getting started"],
  ["use-cases", "Use cases"],
  ["concepts", "Concepts"],
  ["cypher", "Cypher"],
  ["hybrid", "Hybrid search"],
  ["protocols", "Protocols and drivers"],
  ["tutorials", "Tutorials"],
  ["performance", "Performance"],
  ["operations", "Operations"],
  ["reference", "API reference"],
  ["contributing", "Contributing"],
];

function walk(dir) {
  return readdirSync(dir).flatMap((f) => {
    const p = join(dir, f);
    return statSync(p).isDirectory() ? walk(p) : /\.mdx?$/.test(f) ? [p] : [];
  });
}

function lookup(path) {
  let v = STATS;
  for (const part of path.split(".")) {
    if (v == null || typeof v !== "object" || !(part in v)) {
      throw new Error(`llms.mjs: unknown stats token ${path}`);
    }
    v = v[part];
  }
  return String(v);
}

// Frontmatter: the flat keys this site uses (title, description, sidebar.order).
function parse(text) {
  const m = text.match(/^---\n([\s\S]*?)\n---\n?/);
  const fm = {};
  let order = null;
  if (m) {
    for (const line of m[1].split("\n")) {
      const kv = line.match(/^(title|description):\s*(.*)$/);
      if (kv) fm[kv[1]] = kv[2].replace(/^["']|["']$/g, "");
      const o = line.match(/^\s+order:\s*(\d+)/);
      if (o) order = Number(o[1]);
    }
  }
  return { fm, order, body: m ? text.slice(m[0].length) : text };
}

function toMarkdown(body, isMdx) {
  let out = body.replace(MARKER, () => changelogMarkdown()).replace(/%%([a-zA-Z0-9_.]+)%%/g, (_, p) => lookup(p));
  if (isMdx) {
    out = out
      .replace(/^import .*$/gm, "")
      .replace(/\{`([^`]*)`\}/g, (_, t) => t.replace(/\$\{stats\.([a-zA-Z0-9_.]+)\}/g, (_, p) => lookup(p)))
      .replace(/^\s*<(Card|LinkCard)\b[^>]*\btitle="([^"]*)"[^>]*\/?>\s*$/gm, "\n**$2**\n")
      .replace(/^\s*<\/?[A-Z][A-Za-z]*\b[^>]*>\s*$/gm, "");
    // Component bodies are indented in the source; outside fenced code that
    // indent would read as a code block.
    let fenced = false;
    out = out
      .split("\n")
      .map((l) => {
        if (/^\s*```/.test(l)) fenced = !fenced;
        return fenced || /^\s*```/.test(l) ? l : l.replace(/^\s+/, "");
      })
      .join("\n");
  }
  // Links from the site's root get its base path, outside fenced code.
  let inFence = false;
  out = out
    .split("\n")
    .map((l) => {
      if (/^\s*```/.test(l)) inFence = !inFence;
      return inFence ? l : l.replace(/\]\((\/[^)\s]*)\)/g, (_, u) => `](${withBase(u)})`);
    })
    .join("\n");
  return out.replace(/\n{3,}/g, "\n\n").trim() + "\n";
}

const pages = walk(CONTENT).map((p) => {
  const rel = relative(CONTENT, p).replace(/\\/g, "/");
  const slug = rel.replace(/\.mdx?$/, "");
  const { fm, order, body } = parse(readFileSync(p, "utf8"));
  if (!fm.title || !fm.description) throw new Error(`llms.mjs: ${rel} lacks a title or description`);
  return { rel, slug, section: slug.includes("/") ? slug.split("/")[0] : "", fm, order, body, mdx: p.endsWith(".mdx") };
});

for (const pg of pages) {
  const out = join(DIST, `${pg.slug}.md`);
  mkdirSync(dirname(out), { recursive: true });
  writeFileSync(out, `# ${pg.fm.title}\n\n> ${pg.fm.description}\n\n${toMarkdown(pg.body, pg.mdx)}`);
}

const release = latestRelease();
const home = pages.find((p) => p.slug === "index");
const lines = [`# PlexariDB`, "", `> ${home ? home.fm.description : ""}`, ""];
lines.push(
  "Each link below is the Markdown copy of a page; drop the `.md` and add a trailing",
  "slash for its HTML.  Start with getting-started/for-agents.md.",
  "",
  `The latest release is ${release.version}.${release.ahead ? "  The pages may describe changes that are not in it yet:" : ""}`,
  ...(release.ahead ? ["getting-started/whats-new.md lists them."] : []),
  "",
  `- [Overview](${BASE}/index.md): ${home ? home.fm.description : ""}`,
  ""
);
const known = new Set(SECTIONS.map(([d]) => d));
const stray = pages.filter((p) => p.section && !known.has(p.section));
if (stray.length) throw new Error(`llms.mjs: no section for ${stray.map((p) => p.rel).join(", ")}`);
for (const [dir, label] of SECTIONS) {
  const inSection = pages
    .filter((p) => p.section === dir)
    .sort((a, b) => (a.order ?? 1e9) - (b.order ?? 1e9) || a.fm.title.localeCompare(b.fm.title));
  if (!inSection.length) continue;
  lines.push(`## ${label}`, "");
  for (const p of inSection) lines.push(`- [${p.fm.title}](${BASE}/${p.slug}.md): ${p.fm.description}`);
  lines.push("");
}
writeFileSync(join(DIST, "llms.txt"), lines.join("\n"));
console.log(`llms.mjs: wrote llms.txt and ${pages.length} Markdown copies into ${DIST}`);
