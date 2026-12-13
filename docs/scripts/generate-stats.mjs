#!/usr/bin/env node
/**
 * generate-stats.mjs
 *
 * Computes the numbers the docs cite (source-file counts, test counts,
 * benchmark multipliers) from the repository itself and writes them to
 * src/data/stats.json. Pages reference them as %%dot.path%% tokens which
 * the remark-stats plugin substitutes at build time — so prose never
 * carries a hand-typed count that can go stale.
 *
 * The openCypher TCK figures come from the newest tck/reports/plexaridb_<date>.json.
 *
 * Benchmark numbers come from the dated bench/comparisons/ldbc_*.json
 * records: for each scale, every field is taken from the NEWEST record
 * that has it (a re-run that only re-measured the SQL path must not
 * erase the Bolt numbers from the prior record).
 *
 * Runs automatically via the predev/prebuild hooks in package.json.
 * The generated stats.json is committed so docs still build from a
 * checkout where the generator cannot run.
 *
 * Usage:
 *   node docs/scripts/generate-stats.mjs
 */

import { existsSync, readFileSync, writeFileSync, readdirSync, mkdirSync } from "node:fs";
import { loadShipped } from "./shipped.mjs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));
const REPO = resolve(__dirname, "../..");
const OUT = resolve(__dirname, "../src/data/stats.json");

// ── helpers ─────────────────────────────────────────────────────────────────

function walk(dir, pred, acc = []) {
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const p = join(dir, e.name);
    if (e.isDirectory()) walk(p, pred, acc);
    else if (pred(p)) acc.push(p);
  }
  return acc;
}

const countFiles = (dir, ext) =>
  walk(join(REPO, dir), (p) => p.endsWith(ext)).length;

// ── codebase counts ─────────────────────────────────────────────────────────

const cSourceFiles = countFiles("src", ".c");
const headerFiles = countFiles("src", ".h");
const algorithmFiles = countFiles("src/engine/algorithms", ".c");
// Floor to the nearest 50 with a "+" so the claim only understates
// ("100+ algorithms") and never silently overstates from file count.
const algorithmsApprox = `${Math.floor(algorithmFiles / 50) * 50}+`;

// Public API surface: the pdb_ functions a default install defines and the
// API reference documents (internal ones are listed there by rule).
const publicFunctions = [...loadShipped().publicNames].filter((n) => n.startsWith("pdb_")).length;

// ── test counts ─────────────────────────────────────────────────────────────

// Counted as scripts/check-doc-counts.sh counts them: the tests the six
// schedules run_regress.sh reads, and the isolation specs less the
// enterprise-only ones (test/enterprise-only.txt), which do not ship; TAP
// scripts likewise.  The list exists only in a tree that also holds the
// enterprise extension's tests: where it is absent, every test counts.
const enterpriseOnlyList = join(REPO, "test/enterprise-only.txt");
const enterpriseOnly = new Set(
  (existsSync(enterpriseOnlyList) ? readFileSync(enterpriseOnlyList, "utf8") : "")
    .split("\n")
    .filter((l) => l && !l.startsWith("#"))
);
const regressSuites = ["main", "hardening", "extended", "cypher_extra", "algorithms", "features"]
  .flatMap((sch) =>
    readFileSync(join(REPO, `test/schedule/${sch}.schedule`), "utf8")
      .split("\n")
      .filter((l) => l.startsWith("test:"))
      .flatMap((l) => l.slice(5).trim().split(/\s+/))
  ).length;
const isolationSpecs = readdirSync(join(REPO, "test/isolation/specs")).filter(
  (f) => f.endsWith(".spec") && !enterpriseOnly.has(`test/isolation/specs/${f}`)
).length;
const tapScripts = readdirSync(join(REPO, "test/tap/t")).filter(
  (f) => f.endsWith(".pl") && !enterpriseOnly.has(`test/tap/t/${f}`)
).length;

const countPytests = (path) =>
  (readFileSync(join(REPO, path), "utf8").match(/^\s*def test_/gm) || [])
    .length;
const restTests = countPytests("test/test_rest_api.py");
const boltTests = walk(
  join(REPO, "drivers/python/tests"),
  (p) => p.endsWith(".py")
).reduce(
  (n, p) => n + (readFileSync(p, "utf8").match(/^\s*def test_/gm) || []).length,
  0
);

// Supported PostgreSQL major versions: the build matrix's (scripts/ci/build-matrix.sh).
const pgMajors = readFileSync(join(REPO, "scripts/ci/build-matrix.sh"), "utf8")
  .match(/^\s*VERSIONS="([0-9 ]+)"/m)[1]
  .trim()
  .split(/\s+/)
  .map(Number)
  .sort((a, b) => a - b);
const pgRange = `${pgMajors[0]}–${pgMajors[pgMajors.length - 1]}`;

// ── openCypher TCK ──────────────────────────────────────────────────────────
// The newest dated report tck/run_tck.py wrote (tck/reports/plexaridb_<date>.json).

const tckReport = readdirSync(join(REPO, "tck/reports"))
  .filter((f) => /^plexaridb_\d{4}-\d{2}-\d{2}\.json$/.test(f))
  .sort()
  .pop();
if (!tckReport) throw new Error("generate-stats: no tck/reports/plexaridb_<date>.json");
const tckJson = JSON.parse(readFileSync(join(REPO, "tck/reports", tckReport), "utf8"));
const tck = {
  pass: tckJson.summary.pass,
  total: tckJson.summary.total,
  date: tckJson.date,
};

// ── benchmark records ───────────────────────────────────────────────────────

const benchDir = join(REPO, "bench/comparisons");
const records = readdirSync(benchDir)
  .filter((f) => /^ldbc_.*comparison.*\.json$/.test(f))
  .map((f) => {
    const j = JSON.parse(readFileSync(join(benchDir, f), "utf8"));
    return { file: f, date: j.date || "0000-00-00", json: j };
  });

// The scale is the file name's, spelled out: a record of another scale
// (ldbc_real_sf30_*) belongs to no row of the table.
const scaleOf = (f) => {
  const m = f.match(/^ldbc_(real_sf\d+|sf\d+)_comparison/);
  return m ? m[1] : null;
};

// The newest record's on-disk size beside Neo4j's: the store file in GB
// from its byte count, Neo4j's from the "<n> GB (<bytes> bytes)" text.
const footprintOf = (recs) => {
  const f = recs.find((r) => r.json.footprint?.store_file_bytes)?.json.footprint;
  const neo = f && String(f.neo4j).match(/\(([\d,]+) bytes\)/);
  if (!neo) return {};
  const ours = f.store_file_bytes, theirs = Number(neo[1].replace(/,/g, ""));
  return {
    store_gb: (ours / 1e9).toFixed(1),
    neo4j_gb: (theirs / 1e9).toFixed(1),
    footprint_ratio: `${(ours / theirs).toFixed(2)}x`,
  };
};

// Per scale, newest-record-that-has-the-field wins, with the date the
// value was measured carried alongside it.
const bench = {};
for (const scale of ["sf1", "sf10", "sf100", "real_sf10", "real_sf100"]) {
  const recs = records
    .filter((r) => scaleOf(r.file) === scale)
    .sort((a, b) => b.date.localeCompare(a.date));
  if (!recs.length) continue;

  const pick = (...keys) => {
    for (const r of recs) {
      const t = r.json.totals || {};
      for (const k of keys) {
        if (t[k] !== undefined) return { value: String(t[k]), date: r.date };
      }
    }
    return null;
  };
  const pickAccuracy = () => {
    for (const r of recs) {
      const a = r.json.accuracy || {};
      if (a.sql_vs_neo4j) return { value: a.sql_vs_neo4j, date: r.date };
    }
    return null;
  };

  const sqlGeomean = pick("sql_geomean_speedup_vs_neo4j", "geomean_speedup_vs_neo4j");
  const sqlSum = pick("sql_sum_speedup_vs_neo4j");
  const sqlWins = pick("sql_wins", "wins");
  const boltGeomean = pick("bolt_geomean_speedup_vs_neo4j");
  const boltWins = pick("bolt_wins");
  const sf100Excl = pick("geomean_speedup_excl_triangle_outlier");

  bench[scale] = {
    dataset: recs.find((r) => r.json.dataset)?.json.dataset ?? "",
    sql_geomean: sqlGeomean?.value ?? "—",
    sql_sum: sqlSum?.value ?? "—",
    sql_wins: (sqlWins?.value ?? "—").replace(/ for plexaridb.*/, ""),
    sql_date: sqlGeomean?.date ?? "",
    bolt_geomean: boltGeomean?.value ?? "—",
    bolt_wins: (boltWins?.value ?? "—").replace(/ for plexaridb.*/, ""),
    bolt_date: boltGeomean?.date ?? "",
    accuracy_sql: pickAccuracy()?.value ?? "",
    ...(sf100Excl ? { geomean_excl_outlier: sf100Excl.value } : {}),
    ...footprintOf(recs),
  };
}

// Headline date for prose: the newest SQL-path measurement across scales.
const benchNewestDate = Object.values(bench)
  .map((b) => b.sql_date)
  .sort()
  .pop();
const benchNewestMonth = benchNewestDate
  ? new Date(benchNewestDate + "T00:00:00Z").toLocaleString("en-US", {
      month: "long",
      year: "numeric",
      timeZone: "UTC",
    })
  : "";

// Mapped Graph freshness: the trigger mode's cost per source row and the
// WAL-apply mode's latency at the default idle interval (100 ms), from the
// newest record of each.
const newestRecord = (prefix) => {
  const f = readdirSync(benchDir).filter((n) => n.startsWith(prefix) && n.endsWith(".json")).sort().pop();
  return f ? { file: f, json: JSON.parse(readFileSync(join(benchDir, f), "utf8")) } : null;
};
const span = (xs, d = 1) => {
  const lo = Math.min(...xs).toFixed(d), hi = Math.max(...xs).toFixed(d);
  return lo === hi ? lo : `${lo}–${hi}`;
};
const freshness = {};
{
  const m2 = newestRecord("freshness_mode2_");
  const m3 = newestRecord("freshness_mode3_");
  if (!m2 || !m3) throw new Error("generate-stats: a freshness record is missing");
  const runs = m2.json.runs;
  const n200 = m3.json.results_n200.idle_100ms;
  Object.assign(freshness, {
    mode2_record: m2.file,
    mode2_date: m2.json.date,
    mode2_runs: runs.length,
    mode2_us_per_row: span(runs.map((r) => r.us_per_row)),
    mode2_overhead_pct: span(runs.map((r) => r.overhead_pct), 0),
    mode3_record: m3.file,
    mode3_date: m3.json.date,
    mode3_p50_n50: span(m3.json.results_n50_three_repeats.idle_100ms.map((r) => r.p50_ms), 0),
    mode3_p50: Math.round(n200.p50_ms),
    mode3_p95: Math.round(n200.p95_ms),
    mode3_p99: Math.round(n200.p99_ms),
  });
}

// ── write ───────────────────────────────────────────────────────────────────

const stats = {
  _generated_by: "docs/scripts/generate-stats.mjs — do not edit by hand",
  code: {
    cSourceFiles,
    headerFiles,
    algorithmFiles,
    algorithmsApprox,
    publicFunctions,
  },
  tests: {
    regressSuites,
    isolationSpecs,
    tapScripts,
    restTests,
    boltTests,
    pgRange,
  },
  tck,
  bench: { ...bench, newestDate: benchNewestDate, newestMonth: benchNewestMonth },
  freshness,
};

mkdirSync(dirname(OUT), { recursive: true });
writeFileSync(OUT, JSON.stringify(stats, null, 2) + "\n");
console.log(`generate-stats: wrote ${OUT}`);
console.log(
  `  code: ${cSourceFiles} .c files, ${algorithmFiles} algorithm files, ${publicFunctions} public functions`
);
console.log(
  `  tests: ${regressSuites} regress, ${isolationSpecs} isolation, ${restTests} REST, ${boltTests} Bolt, PG ${pgRange}`
);
for (const [s, b] of Object.entries(bench))
  console.log(`  bench.${s}: SQL ${b.sql_geomean} (${b.sql_date}), Bolt ${b.bolt_geomean} (${b.bolt_date})`);
