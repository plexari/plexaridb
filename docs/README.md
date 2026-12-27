# PlexariDB Documentation

`docs/` holds two things and nothing else (`scripts/check-public-tree.sh`
holds it to that):

- **The docs site**, an [Astro Starlight](https://starlight.astro.build/)
  project: the pages are `src/content/docs/`, everything a user reads.
- **The contributor docs**: `COMMENT_STYLE.md`,
  `security/` (threat model, audit tooling, the review playbook) and
  `assets/`.

## Layout

```
docs/
├── astro.config.mjs          # site config + sidebar
├── src/content/docs/         # the pages
│   ├── index.mdx             # landing page
│   ├── getting-started/      # installation, quickstart, Neo4j migration
│   ├── use-cases/            # workloads built on the one snapshot
│   ├── concepts/             # architecture, graph model, mapped graph, topology mode, ...
│   ├── cypher/               # language guide + support matrix
│   ├── hybrid/               # vector / full-text / hybrid search
│   ├── protocols/            # Bolt, health and metrics
│   ├── tutorials/            # end-to-end, runnable walkthroughs
│   ├── performance/          # benchmarks (dated, reproducible) + tuning
│   ├── operations/           # deployment, backups, freshness, WAL-apply, ...
│   ├── reference/            # GENERATED, except known-issues.md
│   └── contributing/         # dev environment, testing
├── src/data/stats.json       # GENERATED counts and benchmark figures
├── src/release-notice.mjs    # the line above every page that names the latest release
└── scripts/
    ├── generate-reference.mjs    # reference/ from the SQL a default install loads
    ├── reference-internal.tsv    # the functions the reference lists as internal, by rule
    ├── reference-notes/          # hand-written notes appended to one function's entry
    ├── shipped.mjs               # what an install defines and the reference documents
    ├── generate-stats.mjs        # src/data/stats.json
    ├── remark-stats.mjs          # fills %%stats%% tokens in the pages
    ├── site.mjs                  # where the site is served: its host and base path
    ├── changelog.mjs             # the latest release and the What's New page, read from CHANGELOG.md
    ├── changelog.test.mjs        # what changelog.mjs reads, on small changelogs and on ours
    ├── remark-changelog.mjs      # puts the changelog in the What's New page
    ├── remark-base.mjs           # puts the base path in front of the pages' root links
    ├── llms.mjs                  # llms.txt and a Markdown copy of every page (postbuild)
    └── check-site.mjs            # internal links resolve and carry the base path; llms.txt lists every page; each names the latest release
```

## Building

No Node on the host is needed: `scripts/ci/docs.sh` builds the site in a
container with a pinned Node, from `package-lock.json`.  It regenerates the
reference and the stats and fails if either changed (the regenerated files
are left in the tree to commit), tests how the changelog is read, builds the
site, checks the build, and
runs `npm audit` on the lockfile: an advisory at any severity fails it, and
so does a registry it cannot reach.  The gate runs it.

The build passes `--force` to Astro, which otherwise keeps a page it rendered
before while the page's own file is unchanged, though `CHANGELOG.md` or
`stats.json`, which fill it in, may have changed.  The dev server keeps it too:
after such a change, start it with `npm run dev -- --force`.

```bash
bash scripts/ci/docs.sh                 # what the gate runs; output in docs/dist/
python3 test/docs/check_examples.py     # every SQL and Cypher example, on a fresh install
```

## Where it is served

The site is served at `https://docs.plexari.com/plexaridb/`: one
product's pages below a path of the host that holds every product's
documentation.  `scripts/site.mjs` is the one definition of that address.
Write a link to another page from the site's root
(`[Querying](/cypher/querying/)`); the build puts the base path in front,
and `check-site.mjs` fails on a built link that lacks it.  The one place
the base is written by hand is a link in a page's front matter (the home
page's hero actions).

`.github/workflows/docs-site.yml` builds the site on every change to it
and publishes it to GitHub Pages once the repository variable
`DOCS_PUBLISH` is `true`.

## Rules

1. **Docs ship with the feature.** Same rule as tests.
2. **`reference/` is generated.** Edit the `COMMENT ON FUNCTION` text in the
   SQL, then run `bash scripts/ci/docs.sh` and commit what it regenerates.
   A function an install defines is documented there, or classed internal by
   a rule in `docs/scripts/reference-internal.tsv`
   (`scripts/check-reference-coverage.sh`); after adding or removing a
   function, `bash scripts/check-reference-coverage.sh --regenerate` first.
3. **Examples run.** `test/docs/check_examples.py` runs each guide page's
   `sql` and `cypher` blocks in order, in one session on a fresh install, as
   a reader pastes them, and compares every result row a page shows (a
   `-- {json}` comment after a statement).  A block that cannot run as
   written carries a marker saying why, and the harness checks the claim;
   the markers are listed at the top of the harness.
4. **Numbers are generated or cited.** A count comes from
   `src/data/stats.json` (`%%code.publicFunctions%%`); a benchmark figure is
   dated and names the record in `bench/comparisons/` and the harness that
   took it.
5. **Frontmatter:** every page needs `title:` and `description:`. The title
   renders as the H1 — start the body at prose or `##`.
6. **Plans, history and internal notes stay out of `docs/`.**
