"""Relative links and #anchors in the repository's Markdown docs resolve.

A broken link in AGENTS.md or docs/ sends an agent to a file that is not there.

Run: python3 -m unittest discover -s Tests/Release -p 'test_doc_links.py'
"""
import hermetic_env  # noqa: F401  (must stay first: scrubs ambient SHEPHERD_*/PI_*)
import os
import re
import unittest
from pathlib import Path

ROOT = Path(os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..")))

LINK = re.compile(r"\[[^\]]*\]\(([^)\s]+)\)")
FENCE = re.compile(r"^\s*(`{3,}|~{3,})")


def read_lines(path):
    return path.read_text(encoding="utf-8").split("\n")


def prose_lines(path):
    """The file's lines outside code fences."""
    out, fenced = [], False
    for line in read_lines(path):
        if FENCE.match(line):
            fenced = not fenced
            continue
        if not fenced:
            out.append(line)
    return out


def slug(title):
    """GitHub's anchor for a heading."""
    t = title.strip().lower().replace("`", "")
    t = re.sub(r"[^\w\- ]", "", t)
    return t.replace(" ", "-")


def anchors(path):
    return {slug(m.group(2)) for m in (re.match(r"^(#{1,6})\s+(.*?)\s*$", l) for l in prose_lines(path)) if m}


def broken_links(path):
    """Relative links in `path` whose file, or whose #anchor in a Markdown file, does not exist."""
    problems = []
    for n, line in enumerate(prose_lines(path), 1):
        for target in LINK.findall(re.sub(r"`[^`]*`", "", line)):
            if re.match(r"^(?:[a-z][a-z0-9+.-]*:|#|/)", target, re.I):
                continue
            file_part, _, frag = target.partition("#")
            dest = (path.parent / file_part).resolve()
            if not dest.is_relative_to(ROOT):
                continue  # A GitHub page such as ../../releases, not a file.
            if not dest.exists():
                problems.append(f"{path.relative_to(ROOT)}:{n}: {target} (no such file)")
            elif frag and dest.suffix == ".md" and slug(frag) not in anchors(dest):
                problems.append(f"{path.relative_to(ROOT)}:{n}: {target} (no such heading)")
    return problems


class LinkTests(unittest.TestCase):
    def test_links_in_every_kept_doc_resolve(self):
        files = [ROOT / n for n in ("AGENTS.md", "DESIGN.md", "ARCHITECTURE.md", "README.md", "CONTRIBUTING.md", "SECURITY.md")]
        files += sorted((ROOT / "docs").rglob("*.md"))
        problems = []
        for f in files:
            problems += broken_links(f)
        self.assertEqual(problems, [])


if __name__ == "__main__":
    unittest.main()
