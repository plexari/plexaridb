/**
 * remark-stats.mjs
 *
 * Replaces %%dot.path%% tokens in Markdown/MDX text with values from
 * src/data/stats.json (produced by generate-stats.mjs), so pages never
 * hand-type counts or benchmark numbers that go stale.
 *
 *   PlexariDB ships %%code.publicFunctions%% pdb_* functions.
 *
 * Tokens are substituted in plain text, emphasis, table cells, and link
 * text — NOT inside code spans or fenced code blocks (code is shown
 * verbatim by design). An unknown token fails the build rather than
 * shipping the raw marker.
 */

import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const STATS_PATH = resolve(
  dirname(fileURLToPath(import.meta.url)),
  "../src/data/stats.json"
);

const TOKEN = /%%([a-zA-Z0-9_.]+)%%/g;

function lookup(stats, path) {
  let v = stats;
  for (const part of path.split(".")) {
    if (v == null || typeof v !== "object" || !(part in v)) return undefined;
    v = v[part];
  }
  return v;
}

function visit(node, fn) {
  fn(node);
  if (node.children) for (const c of node.children) visit(c, fn);
}

export default function remarkStats() {
  // Read per-build (not at import time) so `astro dev` picks up a
  // regenerated stats.json without a restart.
  return (tree, file) => {
    const stats = JSON.parse(readFileSync(STATS_PATH, "utf8"));
    visit(tree, (node) => {
      if (node.type !== "text" || !node.value.includes("%%")) return;
      node.value = node.value.replace(TOKEN, (raw, path) => {
        const v = lookup(stats, path);
        if (v === undefined || typeof v === "object") {
          throw new Error(
            `remark-stats: unknown stats token "${raw}" in ${file.path} — ` +
              `regenerate with: node docs/scripts/generate-stats.mjs`
          );
        }
        return String(v);
      });
    });
  };
}
