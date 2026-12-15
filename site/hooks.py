"""MkDocs hooks: the README as the front page, links that work both on
GitHub and on the site, and long names that wrap in the table of contents.

The docs are written for GitHub: links are relative paths in the repo. A
link to a page that's on the site stays a relative link to it; a link to
anything else in the repo (source files, pages left off the site) becomes a
link to that file on GitHub, at the commit the site is built from.

Environment:
  NETNS_REPO  the repo's root, which docs_dir is in
  NETNS_REV   the commit to link to (default: main)
"""

import os
import posixpath
import re

ROOT = os.environ["NETNS_REPO"]
GITHUB = "https://github.com/allen-liaoo/netns-nixos/blob/{}/".format(
    os.environ.get("NETNS_REV", "main")
)

# docs/index.md holds only this; the page is the README.
README = "<!-- README -->"

# [text](target): the target has no spaces, and no title.
LINK = re.compile(r"(\]\()([^)\s]+)(\))")
EXTERNAL = re.compile(r"^([a-z][a-z0-9+.-]*:|#|/)")


def on_page_markdown(markdown, page, config, files):
    docs = os.path.relpath(config["docs_dir"], ROOT)
    # The directory the page's links are relative to, in the repo.
    page_dir = posixpath.dirname(posixpath.join(docs, page.file.src_uri))
    base = page_dir
    if markdown.strip() == README:
        with open(os.path.join(ROOT, "README.md"), encoding="utf-8") as f:
            markdown = f.read()
        base = ""

    def rewrite(m):
        target = m.group(2)
        if EXTERNAL.match(target):
            return m.group(0)
        path, hash, fragment = target.partition("#")
        in_repo = posixpath.normpath(posixpath.join(base, path))
        if in_repo.startswith(docs + "/"):
            on_site = files.get_file_from_path(posixpath.relpath(in_repo, docs))
            if on_site is not None and not on_site.inclusion.is_excluded():
                new = posixpath.relpath(in_repo, page_dir) + hash + fragment
                return m.group(1) + new + m.group(3)
        return m.group(1) + GITHUB + in_repo + hash + fragment + m.group(3)

    return LINK.sub(rewrite, markdown)


# A dot inside a word: option names (networking.namespaces.<name>.veths) have
# no spaces, so the narrow table of contents, which clips what doesn't fit,
# would cut them off. A break after each dot lets them wrap instead.
DOT = re.compile(r"\.(?=[\w&*])")


def on_page_content(html, page, config, files):
    def wrap(items):
        for item in items:
            item.title = DOT.sub(".<wbr>", item.title)
            wrap(item.children)

    wrap(page.toc)
    return html
