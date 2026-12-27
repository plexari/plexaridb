/**
 * changelog.mjs
 *
 * Reads the repository's CHANGELOG.md for the site: which release is the
 * latest, whether main holds changes that no release has, and the text of
 * the "What's new" page.  The page and the notice on every page are filled
 * in when the site is built, so there is no copy of the changelog to keep
 * current.
 */

import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const CHANGELOG = resolve(dirname(fileURLToPath(import.meta.url)), "../../CHANGELOG.md");
const REPOSITORY = "https://github.com/plexari/plexaridb/blob/main/";
const PAGES = "docs/src/content/docs/";

/** A page holds this line where the changelog's text goes. */
export const MARKER = "%%changelog%%";

/**
 * The changelog's sections, newest first: { version, date, body }, with
 * version null for the Unreleased one.
 */
export function sections(text = readFileSync(CHANGELOG, "utf8")) {
  const out = [];
  for (const part of text.split(/^(?=## )/m).slice(1)) {
    const end = part.indexOf("\n");
    const heading = part.slice(0, end).trimEnd();
    const body = part.slice(end + 1).trim();
    if (heading === "## [Unreleased]") {
      out.push({ version: null, date: null, body });
      continue;
    }
    const m = heading.match(/^## \[(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)\] - (\d{4}-\d{2}-\d{2})$/);
    if (!m) throw new Error(`changelog.mjs: CHANGELOG.md has a heading this script cannot read: ${heading}`);
    out.push({ version: m[1], date: m[2], body });
  }
  return out;
}

/**
 * { version, ahead }: the latest release, which a pre-release (0.2.0-rc.1)
 * is not, and whether the changelog lists changes made after it.
 */
export function latestRelease(all = sections()) {
  const at = all.findIndex((s) => s.version && !s.version.includes("-"));
  if (at < 0) throw new Error("changelog.mjs: CHANGELOG.md shows no release");
  return { version: all[at].version, ahead: all.slice(0, at).some((s) => s.body !== "") };
}

/** The sentences that name the latest release, above every page and in llms.txt. */
export function releaseLine({ version, ahead }) {
  const line = `The latest release is ${version}.`;
  return ahead ? `${line} These pages may describe changes that are not in it yet.` : line;
}

// The lines that name an entry's tests are for contributors; the page
// leaves them out and links to the file, which has them.
function withoutTests(body) {
  let dropping = false;
  return body
    .split("\n")
    .filter((line) => {
      if (/^  - \*\*Test:\*\*/.test(line)) dropping = true;
      else if (!/^ {4,}\S/.test(line)) dropping = false;
      return !dropping;
    })
    .join("\n");
}

// The changelog links to files by their path in the repository: a page of
// this site becomes a link from the site's root, any other file a link to
// GitHub.
function siteLinks(body) {
  return body.replace(/\]\((?![a-z]+:|#|\/)([^)\s]+)\)/g, (_, target) => {
    const [path, anchor] = target.split("#");
    const hash = anchor ? `#${anchor}` : "";
    if (!path.startsWith(PAGES)) return `](${REPOSITORY}${path}${hash})`;
    const slug = path.slice(PAGES.length).replace(/\.mdx?$/, "");
    return `](/${slug === "index" ? "" : `${slug}/`}${hash})`;
  });
}

/** The changelog as the Markdown of the "What's new" page. */
export function changelogMarkdown(all = sections()) {
  return all
    .filter((s) => s.version || s.body)
    .map((s) => {
      const heading = s.version
        ? `## ${s.version} (${s.date})`
        : "## Not released yet\n\nThese changes are in the source code on GitHub and in no release.";
      return `${heading}\n\n${siteLinks(withoutTests(s.body))}`;
    })
    .join("\n\n");
}
