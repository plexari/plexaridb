/**
 * remark-base.mjs
 *
 * Puts the site's base path (scripts/site.mjs) in front of every link a
 * page writes from the site's root: Markdown links, images and link
 * definitions, and the href and src of a component in an MDX page
 * (<LinkCard href="/cypher/overview/">).  Astro prefixes the links it
 * builds itself, the sidebar's among them, and leaves a page's own alone.
 *
 * A link in a page's front matter (the home page's hero actions) is not
 * part of the document this plugin sees and is written with the base in
 * the page; check-site.mjs fails on one that lacks it.
 */

import { withBase } from "./site.mjs";

function visit(node, fn) {
  fn(node);
  if (node.children) for (const c of node.children) visit(c, fn);
}

export default function remarkBase() {
  return (tree) => {
    visit(tree, (node) => {
      if (node.type === "link" || node.type === "image" || node.type === "definition") {
        node.url = withBase(node.url);
      } else if (node.type === "mdxJsxFlowElement" || node.type === "mdxJsxTextElement") {
        for (const attr of node.attributes || []) {
          if (attr.type === "mdxJsxAttribute" && (attr.name === "href" || attr.name === "src")) {
            attr.value = withBase(attr.value);
          }
        }
      }
    });
  };
}
