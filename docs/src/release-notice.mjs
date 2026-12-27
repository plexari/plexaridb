/**
 * release-notice.mjs
 *
 * The line above every page that names the latest release.  The site is
 * built from the main branch, so while main holds changes that no release
 * has, the line says so.
 */

import { defineRouteMiddleware } from "@astrojs/starlight/route-data";
// The build moves this module, so the file comes in as text: a path worked
// out when the page is made would not lead to it.
import changelog from "../../CHANGELOG.md?raw";
import { latestRelease, releaseLine, sections } from "../scripts/changelog.mjs";
import { withBase } from "../scripts/site.mjs";

const line = releaseLine(latestRelease(sections(changelog)));
const content = `${line} <a href="${withBase("/getting-started/whats-new/")}">What’s new</a>`;

export const onRequest = defineRouteMiddleware((context) => {
  context.locals.starlightRoute.entry.data.banner ??= { content };
});
