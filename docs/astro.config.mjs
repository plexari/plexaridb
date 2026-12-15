import { defineConfig } from 'astro/config';
import starlight from '@astrojs/starlight';
import { unified } from '@astrojs/markdown-remark';
import remarkStats from './scripts/remark-stats.mjs';
import remarkBase from './scripts/remark-base.mjs';
import { SITE, BASE } from './scripts/site.mjs';

export default defineConfig({
  // Where the site is served (scripts/site.mjs): one product's pages
  // below a path of the host that holds every product's documentation.
  site: SITE,
  base: BASE,
  markdown: {
    // Substitutes %%dot.path%% tokens from src/data/stats.json so counts
    // and benchmark numbers are computed from the repo, never hand-typed.
    // See scripts/generate-stats.mjs (runs via predev/prebuild).
    // remark-stats is a remark plugin, so the site uses the unified()
    // processor from @astrojs/markdown-remark (a direct dependency for
    // this reason) instead of Astro's default, Satteri.
    processor: unified({
      remarkPlugins: [remarkStats, remarkBase],
    }),
  },
  integrations: [
    starlight({
      title: 'PlexariDB',
      description:
        'Cypher, 100+ graph algorithms, vector search, and full-text search inside PostgreSQL — one engine, one MVCC snapshot.',
      social: [
        { icon: 'github', label: 'GitHub', href: 'https://github.com/plexari/plexaridb' },
      ],
      customCss: ['./src/styles/custom.css'],
      editLink: {
        baseUrl: 'https://github.com/plexari/plexaridb/edit/main/docs/',
      },
      sidebar: [
        {
          label: 'Getting Started',
          items: [
            { slug: 'getting-started/installation' },
            { slug: 'getting-started/quickstart' },
            { slug: 'getting-started/neo4j-migration' },
            { slug: 'getting-started/for-agents' },
          ],
        },
        {
          label: 'Use Cases',
          items: [{ autogenerate: { directory: 'use-cases' } }],
        },
        {
          label: 'Concepts',
          items: [{ autogenerate: { directory: 'concepts' } }],
        },
        {
          label: 'Cypher',
          items: [{ autogenerate: { directory: 'cypher' } }],
        },
        {
          label: 'Hybrid Search',
          items: [{ autogenerate: { directory: 'hybrid' } }],
        },
        {
          label: 'Protocols & Drivers',
          items: [{ autogenerate: { directory: 'protocols' } }],
        },
        {
          label: 'Tutorials',
          items: [{ autogenerate: { directory: 'tutorials' } }],
        },
        {
          label: 'Performance',
          items: [{ autogenerate: { directory: 'performance' } }],
        },
        {
          label: 'API Reference',
          items: [{ autogenerate: { directory: 'reference' } }],
        },
        {
          label: 'Operations',
          items: [{ autogenerate: { directory: 'operations' } }],
        },
        {
          label: 'Contributing',
          items: [{ autogenerate: { directory: 'contributing' } }],
        },
      ],
    }),
  ],
});
