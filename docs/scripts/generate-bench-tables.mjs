#!/usr/bin/env node
/**
 * generate-bench-tables.mjs
 *
 * Writes the per-query tables of the benchmark page from the archived run
 * records, so no figure in them is typed by hand.  A table is a region of
 * the page between two markers:
 *
 *   <!-- bench-table: <kind> <record> -->
 *   ...generated...
 *   <!-- /bench-table -->
 *
 * <record> is a path under bench/comparisons/, a record git tracks: a raw
 * run under results/ is ignored by git and exists only where it was made,
 * so a page that named one would not build anywhere else
 * (scripts/check-bench-records.sh).  The kinds:
 *
 *   median   an LDBC comparison record (ldbc_*.json): each query's median on
 *            each path, and the ratio to Neo4j; the Bolt columns appear when
 *            the record measured Bolt.  The geomean rows come from the
 *            record's totals.
 *   p95      an LDBC comparison record with parameter sets: each query's
 *            p50 / p95 on each engine.
 *   hybrid   a hybrid record (hybrid_*.json): each query's median and p95,
 *            from the rows of the run it records.
 *   rw       the reads-under-writes artifact (snb_read_write_sf100.json),
 *            with a third word naming one of the tables its folder
 *            (bench/snb/rw_artifact.py) printed into tables_md: copied as
 *            the artifact holds it, except that a table with more than four
 *            value columns is split into tables of even width.
 *   rls      a row-security record (rls_*.json, bench/rls/run.py): each
 *            read's time in each pass, with a role's ratio to the superuser.
 *   rls-values  the same record's label counts as each pass saw them.
 *   rls-scale  a row-security record on the generated graph
 *            (rls_scale_*.json, bench/rls/scale.py): one row per pass,
 *            each read's time with its ratio to the superuser, and whether
 *            the pass's counts and rows were checked equal.
 *   rls-algorithms  the same kind of record run with --algorithms: one
 *            row per pass on the store, each whole-graph algorithm's time
 *            with its ratio to the superuser's.
 *
 * Run by scripts/ci/docs.sh, which fails when the page differs from what
 * this writes.
 *
 *   node scripts/generate-bench-tables.mjs
 */

import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const DOCS = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const REPO = resolve(DOCS, "..");
const BENCH = join(REPO, "bench/comparisons");
const PAGES = ["src/content/docs/performance/benchmarks.md",
               "src/content/docs/performance/read-write-mix.md"];

const NAMES = {
  ic1: "IC1 friends by name", ic2: "IC2 recent messages",
  ic3: "IC3 friends in countries", ic4: "IC4 new topics",
  ic5: "IC5 forum activity", ic6: "IC6 tag co-occurrence",
  ic7: "IC7 recent likers", ic8: "IC8 recent replies",
  ic9: "IC9 messages of friends of friends", ic10: "IC10 friend recommendation",
  ic11: "IC11 friends at company", ic12: "IC12 expert search",
  ic13: "IC13 shortest path", ic14: "IC14 trusted paths",
  is1: "IS1 person profile", is2: "IS2 person recent messages",
  is3: "IS3 person friends", is4: "IS4 message content",
  is5: "IS5 message creator", is6: "IS6 message forum",
  is7: "IS7 message replies",
  community: "Community detection", pagerank: "PageRank", triangle: "Triangle count",
};
const ORDER = Object.keys(NAMES);
const HYBRID = {
  h1: "H1 graph (2 hops) + vector + full-text, one statement",
  h5: "H5 graph alone (the neighbourhood's messages, counted)",
  h2: "H2 vector alone (HNSW)",
  h3: "H3 full-text alone (the registered index's GIN, ranked)",
  h4: "H4 `pdb_hybrid_search` (RRF over text, vector and degree)",
};

const short = (key) => {
  const k = key.replace(/^(interactive|performance)\./, "");
  const m = k.match(/^(ic\d+|is\d+)_/);
  if (m) return m[1];
  for (const n of ["community", "pagerank", "triangle"]) if (k.startsWith(n)) return n;
  throw new Error(`generate-bench-tables: no name for query ${key}`);
};

const median = (xs) => {
  const s = [...xs].sort((a, b) => a - b);
  const n = s.length;
  return n ? (n % 2 ? s[(n - 1) / 2] : (s[n / 2 - 1] + s[n / 2]) / 2) : undefined;
};

const ms = (v) => {
  if (v === undefined || v === null) return "—";
  const d = v < 10 ? 2 : 1;
  return v.toLocaleString("en-US", { minimumFractionDigits: d, maximumFractionDigits: d });
};
const msu = (v) => (v === undefined || v === null ? "—" : `${ms(v)} ms`);

// An accuracy note's tally, without emphasis or the explanation after a dash.
const clean = (s) => s.replace(/\*\*/g, "").split(" \u2014 ")[0];

const fmtRatio = (r) => (r < 1 ? `**${r.toFixed(2)}x (Neo4j wins)**`
  : `${r.toLocaleString("en-US", { minimumFractionDigits: 1, maximumFractionDigits: 1 })}x`);
const ratio = (neo, ours) => (neo === undefined || ours === undefined ? "—" : fmtRatio(neo / ours));

function medianTable(rec) {
  const q = rec.per_query || rec.queries;
  const rows = Object.entries(q).map(([k, v]) => {
    const sql = v.plexaridb_median_ms ?? median(v.plexaridb_runs_ms || []);
    const bolt = v.plexaridb_bolt_median_ms ?? median(v.plexaridb_bolt_runs_ms || []);
    const failed = v.neo4j_failed || v.neo4j_not_run;
    const neo = failed ? undefined : v.neo4j_median_ms ?? median(v.neo4j_runs_ms || []);
    const sqlX = v.sql_speedup_vs_neo4j ?? v.speedup_vs_neo4j ?? v.speedup;
    return { id: short(k), sql, bolt, neo, failed, sqlX, boltX: v.bolt_speedup_vs_neo4j };
  }).sort((a, b) => ORDER.indexOf(a.id) - ORDER.indexOf(b.id));
  const hasBolt = rows.some((r) => r.bolt !== undefined);
  const out = [];
  if (hasBolt) {
    out.push("| Query | PlexariDB SQL | PlexariDB Bolt | Neo4j | SQL vs Neo4j | Bolt vs Neo4j |",
             "|---|---:|---:|---:|---:|---:|");
  } else {
    out.push("| Query | PlexariDB SQL | Neo4j | SQL vs Neo4j |", "|---|---:|---:|---:|");
  }
  for (const r of rows) {
    const neo = r.failed ? "failed" : msu(r.neo);
    // The record's own ratio where it stores one, else the medians' quotient.
    const vs = (ours, stored) => (r.failed ? "Neo4j failed"
      : typeof stored === "number" ? fmtRatio(stored) : ratio(r.neo, ours));
    out.push(hasBolt
      ? `| ${NAMES[r.id]} | ${msu(r.sql)} | ${msu(r.bolt)} | ${neo} | ${vs(r.sql, r.sqlX)} | ${r.bolt === undefined ? "—" : vs(r.bolt, r.boltX)} |`
      : `| ${NAMES[r.id]} | ${msu(r.sql)} | ${neo} | ${vs(r.sql, r.sqlX)} |`);
  }
  const t = rec.totals;
  const sqlX = t.sql_geomean_speedup_vs_neo4j ?? t.geomean_speedup_vs_neo4j;
  const excl = t.geomean_speedup_excl_triangle_outlier;
  if (t.plexaridb_geomean_ms_on_shared_queries !== undefined) {
    const n = rows.filter((r) => !r.failed).length;
    out.push(`| **Geomean, the ${n} with a Neo4j result** | **${ms(t.plexaridb_geomean_ms_on_shared_queries)} ms** | | **${ms(t.neo4j_geomean_ms_on_sql_queries)} ms** | **${sqlX}** | |`);
    if (hasBolt && t.plexaridb_bolt_geomean_ms_on_shared_queries !== undefined) {
      out.push(`| **Geomean, the ${n} both ran over Bolt** | | **${ms(t.plexaridb_bolt_geomean_ms_on_shared_queries)} ms** | **${ms(t.neo4j_geomean_ms_on_bolt_queries)} ms** | | **${t.bolt_geomean_speedup_vs_neo4j}** |`);
    }
  } else if (hasBolt) {
    out.push(`| **Geomean** | **${ms(t.plexaridb_geomean_ms)} ms** | **${t.plexaridb_bolt_geomean_ms === undefined ? "—" : ms(t.plexaridb_bolt_geomean_ms) + " ms"}** | **${ms(t.neo4j_geomean_ms)} ms** | **${sqlX}** | **${t.bolt_geomean_speedup_vs_neo4j ?? "—"}** |`);
  } else {
    out.push(`| **Geomean** | **${ms(t.plexaridb_geomean_ms)} ms** | **${ms(t.neo4j_geomean_ms)} ms** | **${sqlX}**${excl ? ` (${excl} without triangle count)` : ""} |`);
  }
  const a = rec.accuracy || {};
  const sqlA = a.sql_vs_neo4j ?? a["PG-SQL_vs_Neo4j"];
  const boltA = a.bolt_vs_neo4j ?? a["PG-Bolt_vs_Neo4j"];
  if (sqlA || boltA) {
    out.push("", "Result accuracy against Neo4j, from the record: " +
      [sqlA && `SQL ${clean(sqlA)}`, boltA && `Bolt ${clean(boltA)}`].filter(Boolean).join("; ") + ".");
  }
  return out;
}

function p95Table(rec) {
  const pair = (p) => (p ? `${ms(p[0])} / ${ms(p[1])}` : "—");
  const rows = Object.entries(rec.per_query)
    .map(([k, v]) => ({ id: short(k), p: v.p50_p95_ms || {}, failed: v.neo4j_failed || v.neo4j_not_run }))
    .sort((a, b) => ORDER.indexOf(a.id) - ORDER.indexOf(b.id));
  return ["| Query | SQL p50 / p95 | Bolt p50 / p95 | Neo4j p50 / p95 |", "|---|---:|---:|---:|",
    ...rows.map((r) => `| ${NAMES[r.id]} | ${pair(r.p.plexaridb)} | ${pair(r.p.plexaridb_bolt)} | ${r.failed ? "failed" : pair(r.p.neo4j)} |`)];
}

function hybridTable(rec) {
  const rows = [...rec.results];
  const id = (q) => q.split("_")[0];
  rows.sort((a, b) => Object.keys(HYBRID).indexOf(id(a.query)) - Object.keys(HYBRID).indexOf(id(b.query)));
  return ["| Query | Median | p95 |", "|---|---:|---:|",
    ...rows.map((r) => {
      if (!HYBRID[id(r.query)]) throw new Error(`generate-bench-tables: no name for ${r.query}`);
      return `| ${HYBRID[id(r.query)]} | ${msu(r.median_ms)} | ${msu(r.p95_ms)} |`;
    })];
}

// The tables of a reads-under-writes artifact, by the start of their heading.
const RW = {
  "sql-ratio": "SQL path, p50 against r0's fresh p50",
  "bolt-ratio": "BOLT path, p50 against r0's fresh p50",
  "sql-growth": "SQL path, p50 ms (n) by the delta's size",
  "checked": "what was checked",
  "final": "final-state check",
  "writers": "writers",
};

function rwTable(rec, which) {
  const head = RW[which];
  if (!head) throw new Error(`generate-bench-tables: no rw table ${which}`);
  const part = rec.tables_md.split(/^### /m).find((p) => p.startsWith(head));
  if (!part) throw new Error(`generate-bench-tables: the artifact has no table "${head}"`);
  return splitWide(part.split("\n").slice(1).filter((l) => l.startsWith("|")));
}

// The row-security record (rls_*.json, written by bench/rls/run.py): one
// row per read, one column per pass.  A hop's cell is the median of its
// timed runs (of each anchor's median, when the record ran each anchor
// several times); a count's is the median of its runs after the first, which
// maps the store into memory; PageRank runs once.  A role's cell carries its ratio to the
// superuser's.  A run that was stopped is left out of the median and the
// cell says how many of the runs finished.
const RLS_READS = [["one hop", "one hop"], ["two hops", "two hops"],
                   ["walk *1..3", "walk of 1 to 3 hops"], ["count Person", "count of Persons"],
                   ["count Comment", "count of Comments"], ["pagerank", "PageRank, top 10"]];

const span = (v) => (v >= 1000
  ? `${(v / 1000).toLocaleString("en-US", { minimumFractionDigits: 1, maximumFractionDigits: 1 })} s`
  : msu(v));

function rlsCell(entry) {
  if (!entry) return [undefined, "not run", ""];
  const all = Array.isArray(entry) ? entry : entry.runs;
  const runs = Array.isArray(entry) && all.length > 1 ? all.slice(1) : all;
  const done = runs.filter((r) => r.ms !== undefined).map((r) => r.ms);
  if (!done.length) return [undefined, "stopped", ""];
  // A record that ran each anchor several times holds each anchor's median;
  // its cell is the median of those, so every anchor weighs the same however
  // many of its runs there were.
  const m = !Array.isArray(entry) && entry.anchor_medians_ms && done.length === runs.length
    ? median(entry.anchor_medians_ms) : median(done);
  return [m, span(m), done.length < runs.length ? `, ${done.length} of ${runs.length} finished` : ""];
}

const times = (r) => (r >= 100 ? `${Math.round(r).toLocaleString("en-US")}x`
  : `${r.toFixed(r >= 10 ? 1 : 2)}x`);

function rlsTable(rec) {
  const passes = Object.keys(rec.passes);
  const base = passes[0];
  const out = [`| read | ${passes.join(" | ")} |`, `|---|${passes.map(() => "---").join("|")}|`];
  for (const [key, label] of RLS_READS) {
    const [b] = rlsCell(rec.passes[base][key]);
    const cells = passes.map((p) => {
      const [m, text, note] = rlsCell(rec.passes[p][key]);
      if (p === base || m === undefined || b === undefined) return text + note;
      return `${text} (${times(m / b)}${note})`;
    });
    out.push(`| ${label} | ${cells.join(" | ")} |`);
  }
  return out;
}

// The rows each pass saw, from the record's values_checked.
function rlsValuesTable(rec) {
  const v = rec.values_checked;
  const passes = Object.keys(v).filter((k) => k !== "note");
  const labels = Object.keys(v[passes[0]]);
  const out = [`| label | ${passes.join(" | ")} |`, `|---|${passes.map(() => "---").join("|")}|`];
  for (const l of labels) out.push(`| ${l} | ${passes.map((p) => v[p][l].toLocaleString("en-US")).join(" | ")} |`);
  return out;
}

// The row-security records on the generated graph (rls_scale_*.json,
// written by bench/rls/scale.py): one row per pass.  A hop is compared with
// the superuser pass that hopped from the same anchors (a tenant's role
// cannot see another tenant's nodes, so each tenant has its own); a count
// and PageRank with the first superuser pass.  The last column says
// whether every count the pass returned equals the record's expected
// count, which plain SQL took as the superuser, and, for a pass on the
// store, whether every hop returned the rows its SQL form returned.
const SCALE_READS = [["one hop", "one hop"], ["two hops", "two hops"], ["walk *1..3", "walk 1..3"],
                     ["count P", "count of P"], ["pagerank", "PageRank"]];
const SQL_FORM = ", SQL form";

function rlsScaleTable(rec) {
  const names = Object.keys(rec.passes);
  const base = names[0];
  const superFor = (tenant) => names.find((n) => n.startsWith("superuser")
    && rec.passes[n].anchor_tenant === tenant);
  const counted = (n) => Object.entries(rec.expected_counts[n] || {}).every(([k, want]) =>
    (rec.passes[n][k] || []).every((r) => r.value === `{'count(n)': ${want}}`));
  const sameRows = (n) => {
    const sql = rec.passes[n + SQL_FORM];
    if (!sql) return true;
    return SCALE_READS.slice(0, 3).every(([k]) =>
      JSON.stringify(rec.passes[n][k].runs.map((r) => r.rows))
        === JSON.stringify(sql[k].runs.map((r) => r.rows)));
  };
  const out = [`| pass | ${SCALE_READS.map(([, l]) => l).join(" | ")} | checked |`,
               `|---|${SCALE_READS.map(() => "---:").join("|")}|---|`];
  for (const n of names) {
    if (n.startsWith("superuser") && n !== base) continue;
    const p = rec.passes[n];
    const cells = SCALE_READS.map(([k], i) => {
      const ref = rec.passes[i < 3 ? superFor(p.anchor_tenant) : base][k];
      const [m, text, note] = rlsCell(p[k]);
      const [b] = rlsCell(ref);
      if (!p[k]) return "—";
      if (n === base || m === undefined || b === undefined) return text + note;
      return `${text} (${times(m / b)}${note})`;
    });
    const ok = counted(n) && sameRows(n);
    const check = n.endsWith(SQL_FORM) || n === base ? (ok ? "counts" : "MISMATCH")
      : (ok ? "counts, rows" : "MISMATCH");
    out.push(`| ${n} | ${cells.join(" | ")} | ${check} |`);
  }
  return out;
}

// The whole-graph algorithms of a record run with --algorithms (run.py's
// ALGORITHMS, after PageRank): one row per pass on the store, each time with
// its ratio to the first superuser pass, which ran over the whole graph.  An
// algorithm's SQL form is not run at this size, so there is no check column.
const SCALE_ALGORITHMS = [["pagerank", "PageRank"], ["connected components", "components"],
                          ["betweenness, 8 sources", "betweenness, 8 sources"],
                          ["global clustering", "global clustering"], ["k-core 2", "k-core 2"],
                          ["triangles K", "triangles of K"], ["average degree", "average degree"]];

function rlsAlgorithmsTable(rec) {
  const names = Object.keys(rec.passes);
  const base = names[0];
  const out = [`| pass | ${SCALE_ALGORITHMS.map(([, l]) => l).join(" | ")} |`,
               `|---|${SCALE_ALGORITHMS.map(() => "---:").join("|")}|`];
  for (const n of names) {
    if ((n.startsWith("superuser") && n !== base) || n.endsWith(SQL_FORM)) continue;
    const cells = SCALE_ALGORITHMS.map(([k]) => {
      const [m, text, note] = rlsCell(rec.passes[n][k]);
      const [b] = rlsCell(rec.passes[base][k]);
      if (n === base || m === undefined || b === undefined) return text + note;
      return `${text} (${times(m / b)}${note})`;
    });
    out.push(`| ${n} | ${cells.join(" | ")} |`);
  }
  return splitWide(out);
}

// A table with more than four value columns does not fit a page, so it is
// written as several tables of even width, each repeating the first column.
const MAX_VALUE_COLUMNS = 4;

function splitWide(lines) {
  if (lines.some((l) => l.includes("\\|"))) return lines;
  const rows = lines.map((l) => l.trim().replace(/^\||\|$/g, "").split("|"));
  const values = rows[0].length - 1;
  if (values <= MAX_VALUE_COLUMNS) return lines;
  const parts = Math.ceil(values / MAX_VALUE_COLUMNS);
  const width = Math.ceil(values / parts);
  const out = [];
  for (let start = 1; start <= values; start += width) {
    if (out.length) out.push("");
    for (const r of rows) out.push(`|${[r[0], ...r.slice(start, start + width)].join("|")}|`);
  }
  return out;
}

const REGION = /(<!-- bench-table: (\S+) (\S+)(?: (\S+))? -->\n)[\s\S]*?(<!-- \/bench-table -->)/g;

// A marker's record, refused by name when it is not there.
function readRecord(page, record) {
  const path = join(BENCH, record);
  if (!existsSync(path))
    throw new Error(`generate-bench-tables: ${page} names the record ${record}, which is not in ` +
                    "bench/comparisons/; a page cites a tracked record, not a raw run");
  return JSON.parse(readFileSync(path, "utf8"));
}

for (const page of PAGES) {
  const path = join(DOCS, page);
  const text = readFileSync(path, "utf8");
  const next = text.replace(REGION, (_all, open, kind, record, which, close) => {
    let body;
    const rec = readRecord(page, record);
    if (kind === "hybrid") body = hybridTable(rec);
    else if (kind === "rw") body = rwTable(rec, which);
    else {
      if (kind === "median") body = medianTable(rec);
      else if (kind === "p95") body = p95Table(rec);
      else if (kind === "rls") body = rlsTable(rec);
      else if (kind === "rls-values") body = rlsValuesTable(rec);
      else if (kind === "rls-scale") body = rlsScaleTable(rec);
      else if (kind === "rls-algorithms") body = rlsAlgorithmsTable(rec);
      else throw new Error(`generate-bench-tables: unknown kind ${kind} in ${page}`);
    }
    return `${open}\n${body.join("\n")}\n\n${close}`;
  });
  if (next !== text) writeFileSync(path, next);
  console.log(`generate-bench-tables: ${page}`);
}
