#!/usr/bin/env python3
"""Checks the built site in dist/: links, one h1, unique titles and
descriptions, valid JSON-LD, sitemap coverage, and the hosts it mentions.
Run from site/ after build.py. Exits 1 on any problem."""
import json, re, sys
from pathlib import Path
from html.parser import HTMLParser

DIST = Path(__file__).resolve().parent.parent / "dist"
problems, hosts, titles, descs = [], {}, {}, {}


class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.refs, self.h1, self.ld, self._ld, self.title, self._t = [], 0, [], None, "", False
        self.meta, self.imgs_no_alt, self.canonical = {}, 0, None

    def handle_starttag(self, tag, a):
        a = dict(a)
        for k in ("href", "src", "poster"):
            if a.get(k):
                self.refs.append(a[k])
        if tag == "h1": self.h1 += 1
        if tag == "title": self._t = True
        if tag == "img" and "alt" not in a: self.imgs_no_alt += 1  # alt="" is fine for decoration
        if tag == "meta" and (a.get("name") or a.get("property")): self.meta[a.get("name") or a.get("property")] = a.get("content", "")
        if tag == "link" and a.get("rel") == "canonical": self.canonical = a.get("href")
        if tag == "script" and a.get("type") == "application/ld+json": self._ld = ""

    def handle_data(self, data):
        if self._t: self.title += data
        if self._ld is not None: self._ld += data

    def handle_endtag(self, tag):
        if tag == "title": self._t = False
        if tag == "script" and self._ld is not None:
            self.ld.append(self._ld); self._ld = None


pages = sorted(DIST.rglob("*.html"))
site = None
for f in pages:
    rel = "/" + str(f.relative_to(DIST)).replace("index.html", "")
    p = Page(); text = f.read_text(); p.feed(text)
    if p.h1 != 1: problems.append(f"{rel}: {p.h1} h1")
    if p.imgs_no_alt: problems.append(f"{rel}: {p.imgs_no_alt} images without alt")
    if "{{" in text: problems.append(f"{rel}: unfilled placeholder")
    if rel != "/404.html":
        titles.setdefault(p.title, []).append(rel)
        descs.setdefault(p.meta.get("description", ""), []).append(rel)
        if not p.canonical: problems.append(f"{rel}: no canonical")
        elif not p.canonical.endswith(rel): problems.append(f"{rel}: canonical {p.canonical}")
        else: site = p.canonical[: -len(rel)]
        for k in ("og:title", "og:description", "og:image", "twitter:card"):
            if not p.meta.get(k): problems.append(f"{rel}: no {k}")
    for block in p.ld:
        try: json.loads(block)
        except Exception as e: problems.append(f"{rel}: JSON-LD {e}")
    for r in p.refs:
        m = re.match(r"https?://([^/]+)", r)
        if m:
            hosts.setdefault(m.group(1), set()).add(rel); continue
        if r.startswith(("mailto:", "#", "data:")): continue
        path = r.split("#")[0].split("?")[0]
        if not path.startswith("/"): problems.append(f"{rel}: relative link {r}"); continue
        target = DIST / path.lstrip("/")
        if target.is_dir(): target = target / "index.html"
        if not target.exists(): problems.append(f"{rel}: broken {r}")
        if "#" in r:
            anchor = r.split("#")[1]
            if anchor and f'id="{anchor}"' not in target.read_text(): problems.append(f"{rel}: no anchor {r}")
for label, seen in (("title", titles), ("description", descs)):
    for value, where in seen.items():
        if len(where) > 1: problems.append(f"duplicate {label} on {where}")
sitemap = (DIST / "sitemap.xml").read_text()
for f in pages:
    rel = "/" + str(f.relative_to(DIST)).replace("index.html", "")
    if rel != "/404.html" and f"{site}{rel}</loc>" not in sitemap: problems.append(f"{rel}: not in sitemap")
print(f"{len(pages)} pages checked")
print("hosts linked:", ", ".join(f"{h} ({len(v)})" for h, v in sorted(hosts.items())))
for p in problems: print("PROBLEM", p)
sys.exit(1 if problems else 0)
