/**
 * changelog.test.mjs
 *
 * What changelog.mjs reads out of a changelog: the latest release, whether
 * main is ahead of it, and the What's New page's text.  Run by
 * scripts/ci/docs.sh:  node --test scripts/changelog.test.mjs
 */

import assert from "node:assert/strict";
import { test } from "node:test";

import { changelogMarkdown, latestRelease, releaseLine, sections } from "./changelog.mjs";

const RELEASED = "## [0.1.0] - 2026-01-02\n\nThe first one.\n";
const ENTRY = "### Fixed\n\n- **A fix.**\n";
const read = (...parts) => sections(`# Changelog\n\nAbout this file.\n\n${parts.join("\n")}`);

test("nothing after the release: main is not ahead, and the page has no unreleased part", () => {
  const all = read("## [Unreleased]\n", RELEASED);
  assert.deepEqual(latestRelease(all), { version: "0.1.0", ahead: false });
  assert.equal(changelogMarkdown(all), "## 0.1.0 (2026-01-02)\n\nThe first one.");
});

test("an unreleased entry puts main ahead and is marked as not released", () => {
  const all = read(`## [Unreleased]\n\n${ENTRY}`, RELEASED);
  assert.deepEqual(latestRelease(all), { version: "0.1.0", ahead: true });
  const page = changelogMarkdown(all);
  assert.match(page, /^## Not released yet\n/);
  assert.ok(page.indexOf("**A fix.**") < page.indexOf("## 0.1.0 (2026-01-02)"));
});

test("a pre-release is not the latest release, and its changes put main ahead", () => {
  const all = read("## [Unreleased]\n", `## [0.2.0-rc.1] - 2026-02-03\n\n${ENTRY}`, RELEASED);
  assert.deepEqual(latestRelease(all), { version: "0.1.0", ahead: true });
  assert.match(changelogMarkdown(all), /^## 0\.2\.0-rc\.1 \(2026-02-03\)\n/);
});

test("the newest of several releases is the latest", () => {
  const all = read("## [Unreleased]\n", `## [0.2.0] - 2026-03-04\n\n${ENTRY}`, RELEASED);
  assert.deepEqual(latestRelease(all), { version: "0.2.0", ahead: false });
});

test("the release line warns of unreleased changes only while there are some", () => {
  assert.equal(releaseLine({ version: "0.1.0", ahead: false }), "The latest release is 0.1.0.");
  assert.equal(
    releaseLine({ version: "0.1.0", ahead: true }),
    "The latest release is 0.1.0. These pages may describe changes that are not in it yet."
  );
});

test("an entry loses its test lines, wrapped ones too, and nothing else", () => {
  const entry = [
    "- **A change.**  What it does,",
    "  over two lines.",
    "  - **Test:** `one`,",
    "    `two`.",
    "  - **Breaking:** do this,",
    "    and this.",
    "- **Another.**",
    "  - **Test:** `three`.",
    "",
    "### Known limits",
  ].join("\n");
  assert.equal(
    changelogMarkdown(read(`## [0.1.0] - 2026-01-02\n\n${entry}\n`)),
    [
      "## 0.1.0 (2026-01-02)",
      "",
      "- **A change.**  What it does,",
      "  over two lines.",
      "  - **Breaking:** do this,",
      "    and this.",
      "- **Another.**",
      "",
      "### Known limits",
    ].join("\n")
  );
});

test("a link to a page stays on the site, and one to another file goes to GitHub", () => {
  const links = [
    ["docs/src/content/docs/cypher/functions.md#points", "/cypher/functions/#points"],
    ["docs/src/content/docs/index.mdx", "/"],
    ["RELEASING.md", "https://github.com/plexari/plexaridb/blob/main/RELEASING.md"],
    ["https://semver.org/", "https://semver.org/"],
  ];
  for (const [from, to] of links) {
    const page = changelogMarkdown(read(`## [0.1.0] - 2026-01-02\n\n[x](${from})\n`));
    assert.ok(page.endsWith(`[x](${to})`), page);
  }
});

test("a heading that is no release, and a changelog with no release, stop the build", () => {
  assert.throws(() => read("## 0.1.0\n"), /cannot read: ## 0\.1\.0/);
  assert.throws(() => latestRelease(read("## [Unreleased]\n")), /shows no release/);
});

test("the notice's inputs and the page come out of this repository's changelog", () => {
  const all = sections();
  assert.match(latestRelease(all).version, /^\d+\.\d+\.\d+$/);
  const page = changelogMarkdown(all);
  assert.doesNotMatch(page, /\*\*Test:\*\*/);
  const breaking = (s) => s.split("**Breaking:**").length;
  assert.equal(breaking(page), breaking(all.map((s) => s.body).join("\n")));
});
