/**
 * remark-changelog.mjs
 *
 * Puts the changelog (changelog.mjs) in the place of the paragraph that
 * holds only %%changelog%%.  It runs before remark-stats.mjs, which fails
 * on a %%token%% it does not know, and before remark-base.mjs, which puts
 * the site's base path in front of the links.
 */

import { MARKER, changelogMarkdown } from "./changelog.mjs";

export default function remarkChangelog() {
  const processor = this;
  return (tree) => {
    const at = tree.children.findIndex(
      (n) => n.type === "paragraph" && n.children.length === 1 && n.children[0].value === MARKER
    );
    if (at >= 0) tree.children.splice(at, 1, ...processor.parse(changelogMarkdown()).children);
  };
}
