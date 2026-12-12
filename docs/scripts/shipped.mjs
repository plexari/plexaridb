/**
 * shipped.mjs
 *
 * What a default install defines (sql/generated/installed_functions.tsv,
 * which scripts/check-reference-coverage.sh holds to a fresh install) and
 * which of it the API reference documents: every function no rule in
 * reference-internal.tsv classes internal.  The reference generator, the
 * stats and the coverage check all read the same two files.
 */

import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const INSTALLED_PATH = resolve(HERE, "../../sql/generated/installed_functions.tsv");
const RULES_PATH = resolve(HERE, "reference-internal.tsv");

export function loadShipped() {
  const shipped = new Map(); // name -> Set(return types)
  for (const line of readFileSync(INSTALLED_PATH, "utf-8").split("\n")) {
    if (!line) continue;
    const [name, ret] = line.split("\t");
    if (!shipped.has(name)) shipped.set(name, new Set());
    shipped.get(name).add(ret);
  }
  const rules = [];
  for (const line of readFileSync(RULES_PATH, "utf-8").split("\n")) {
    if (!line.trim() || line.startsWith("#")) continue;
    const [kind, pattern, reason] = line.split("\t");
    rules.push({ kind, re: new RegExp(pattern), pattern, reason, count: 0 });
  }
  const publicNames = new Set();
  for (const name of shipped.keys()) {
    const rule = rules.find((r) =>
      r.kind === "name" ? r.re.test(name) : [...shipped.get(name)].some((t) => r.re.test(t))
    );
    if (rule) rule.count++;
    else publicNames.add(name);
  }
  return { shipped, rules, publicNames };
}
