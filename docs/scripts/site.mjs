/**
 * site.mjs
 *
 * Where the built site is served: the one definition the Astro
 * configuration, the link plugin, the Markdown copies and the site check
 * share.
 *
 * The site is one product's documentation under a host that holds every
 * product's, so it is served below a path, BASE, and a link written from
 * the site's root ("/cypher/querying/") names a page of another site
 * unless BASE is put in front of it.  Pages are written with root links;
 * remark-base.mjs and llms.mjs put BASE in front, and check-site.mjs fails
 * on a link the build left without it.
 */

export const SITE = "https://docs.plexari.com";
export const BASE = "/plexaridb";

/** A link from the site's root, with BASE in front; any other link as it is. */
export function withBase(url) {
  if (typeof url !== "string" || !url.startsWith("/") || url.startsWith("//")) return url;
  if (url === BASE || url.startsWith(BASE + "/")) return url;
  return BASE + url;
}
