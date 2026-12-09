#!/usr/bin/env python3
"""Build the TodayFlow website into site/dist (static files, no framework).

    python3 site/build.py            # build
    python3 site/build.py --serve    # build, then serve dist on http://localhost:8931

SITE_URL sets the public address used in canonical links, the sitemap and
social cards (default https://todayflow.miulabs.app).
"""
import html, json, os, plistlib, re, shutil, subprocess, sys
from datetime import date
from pathlib import Path

import markdown

ROOT = Path(__file__).resolve().parent
REPO = ROOT.parent
SRC, PUBLIC, DIST = ROOT / "src", ROOT / "public", ROOT / "dist"
SITE_URL = os.environ.get("SITE_URL", "https://todayflow.miulabs.app").rstrip("/")
APP_STORE = "https://apps.apple.com/us/app/todayflow-tasks/id6839433687"
APP_ID = "6839433687"
GITHUB = "https://github.com/amiu888/todayflow"
MAC_VERSION = plistlib.loads((REPO / "Resources/Info.plist").read_bytes())["CFBundleShortVersionString"]
MAC_DMG = f"{GITHUB}/releases/download/v{MAC_VERSION}/TodayFlow-{MAC_VERSION}.dmg"
TODAY = date.today().isoformat()

sys.path.insert(0, str(SRC))
from content import IPHONE_TUTORIALS, MAC_GUIDES, SETUPS, FAQ  # noqa: E402

PAGES = []  # (path, lastmod priority) for the sitemap


def esc(s):
    return html.escape(s, quote=True)


def probe(path):
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height:format=duration",
         "-of", "json", str(path)], capture_output=True, text=True, check=True).stdout
    j = json.loads(out)
    return j["streams"][0]["width"], j["streams"][0]["height"], float(j["format"]["duration"])


def image_size(path):
    out = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(path)], capture_output=True, text=True).stdout
    w = int(re.search(r"pixelWidth: (\d+)", out).group(1))
    h = int(re.search(r"pixelHeight: (\d+)", out).group(1))
    return w, h


def clip(name, label, kind=None, autoplay=False):
    """A video figure. kind: phone | mac (guessed from the shape)."""
    path = PUBLIC / "clips" / f"{name}.mp4"
    if not path.exists():
        raise SystemExit(f"missing clip {path}")
    w, h, dur = probe(path)
    kind = kind or ("phone" if h > w else "mac")
    poster = f"/clips/{name}.jpg" if (PUBLIC / "clips" / f"{name}.jpg").exists() else ""
    attrs = 'autoplay loop muted playsinline' if autoplay else 'controls muted playsinline preload="none"'
    return (f'<figure class="clip clip--{kind}"><video {attrs} width="{w}" height="{h}" '
            f'{"poster=" + chr(34) + poster + chr(34) if poster else ""} aria-label="{esc(label)}" data-clip="{name}">'
            f'<source src="/clips/{name}.mp4" type="video/mp4"></video></figure>')


def img(src, alt, cls="", lazy=True):
    path = PUBLIC / src.lstrip("/")
    if not path.exists():
        raise SystemExit(f"missing image {path}")
    w, h = image_size(path)
    if cls and "mac-shot" in cls:
        pass
    return (f'<img src="{src}" alt="{esc(alt)}" width="{w}" height="{h}"'
            f'{" class=" + chr(34) + cls + chr(34) if cls else ""}{" loading=lazy decoding=async" if lazy else ""}>')


def iso_duration(seconds):
    s = round(seconds)
    return f"PT{s // 60}M{s % 60}S" if s >= 60 else f"PT{s}S"


def video_ld(name, title, description):
    w, h, dur = probe(PUBLIC / "clips" / f"{name}.mp4")
    return {"@type": "VideoObject", "name": title, "description": description,
            "thumbnailUrl": f"{SITE_URL}/clips/{name}.jpg", "contentUrl": f"{SITE_URL}/clips/{name}.mp4",
            "uploadDate": TODAY, "duration": iso_duration(dur), "width": w, "height": h}


def breadcrumbs_ld(trail):
    return {"@type": "BreadcrumbList", "itemListElement": [
        {"@type": "ListItem", "position": i + 1, "name": name, "item": SITE_URL + path}
        for i, (name, path) in enumerate(trail)]}


def fill(text, _strict=False, **vars):
    def macro(m):
        kind, args = m.group(1), [a.strip() for a in m.group(2).split("|")]
        if kind == "clip":
            return clip(*args)
        if kind == "autoclip":
            return clip(args[0], args[1], args[2] if len(args) > 2 else None, autoplay=True)
        if kind == "img":
            return img(*args)
        raise SystemExit(f"unknown macro {kind}")
    text = re.sub(r"\{\{(clip|autoclip|img):([^}]+)\}\}", macro, text)
    for k, v in vars.items():
        text = text.replace("{{" + k + "}}", str(v))
    left = re.findall(r"\{\{[a-z_]+\}\}", text) if _strict else None
    if left:
        raise SystemExit(f"unfilled {set(left)}")
    return text


LAYOUT = (SRC / "layout.html").read_text()
COMMON = dict(app_store=APP_STORE, mac_dmg=MAC_DMG, mac_version=MAC_VERSION, github=GITHUB, year=TODAY[:4], app_id=APP_ID)


def write(path, title, description, body, ld=None, og_type="website", crumbs=None, priority="0.6", noindex=False, body_class=""):
    """path: '/', '/setup/', … Writes dist/<path>/index.html."""
    canonical = SITE_URL + path
    graph = list(ld or [])
    if crumbs:
        graph.append(breadcrumbs_ld(crumbs))
    ld_html = ""
    if graph:
        ld_html = '<script type="application/ld+json">' + json.dumps(
            {"@context": "https://schema.org", "@graph": graph}, ensure_ascii=False).replace("</", "<\\/") + "</script>"
    crumb_html = ""
    if crumbs and len(crumbs) > 1:
        parts = [f'<a href="{p}">{esc(n)}</a>' for n, p in crumbs[:-1]] + [f'<span aria-current="page">{esc(crumbs[-1][0])}</span>']
        crumb_html = '<nav class="crumbs wrap" aria-label="Breadcrumb">' + '<span class="sep" aria-hidden="true">/</span>'.join(parts) + "</nav>"
    page = fill(LAYOUT, _strict=True, title=esc(title), description=esc(description), canonical=canonical, og_type=og_type,
                og_image=SITE_URL + "/img/og.jpg", ld=ld_html, crumbs=crumb_html, body_class=body_class,
                robots="noindex" if noindex else "index,follow,max-image-preview:large,max-video-preview:-1",
                body=fill(body, **COMMON), **COMMON)
    out = DIST / path.strip("/") / "index.html" if path != "/404.html" else DIST / "404.html"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(page)
    if not noindex:
        PAGES.append((path, priority))
    assert 30 <= len(title) <= 70, f"title length {len(title)}: {title}"
    assert 70 <= len(description) <= 165, f"description length {len(description)}: {description}"


def partial(name):
    return (SRC / "pages" / name).read_text()


def steps_html(steps, clip_name=None):
    items = []
    for s in steps:
        t = s.get("t")
        target = s.get("clip") or clip_name
        seek = f' data-seek="{t}" data-for="{target}"' if (t is not None and target) else ""
        stamp = f'<button class="stamp" type="button"{seek} aria-label="Play from {int(t) // 60}:{int(t) % 60:02d}">{int(t) // 60}:{int(t) % 60:02d}</button>' if seek else ""
        items.append(f'<li><div class="step-text">{s["text"]}</div>{stamp}</li>')
    return '<ol class="steps">' + "".join(items) + "</ol>"


def howto_ld(title, description, steps, clip_name):
    plain = lambda t: re.sub(r"<[^>]+>", "", t)
    ld = {"@type": "HowTo", "name": title, "description": description,
          "step": [{"@type": "HowToStep", "position": i + 1, "text": plain(s["text"])} for i, s in enumerate(steps)]}
    if clip_name:
        ld["video"] = video_ld(clip_name, title, description)
    return ld


def tutorial_page(t, section, section_path, others):
    path = f"{section_path}{t['slug']}/"
    video = clip(t["clip"], t["title"]) if t.get("clip") else ""
    more = "".join(f'<li><a href="{section_path}{o["slug"]}/">{esc(o["title"])}</a></li>' for o in others if o["slug"] != t["slug"])
    body = f'''
<article class="tutorial wrap">
  <header class="page-head">
    <p class="kicker">{esc(section)} tutorial</p>
    <h1>{esc(t["title"])}</h1>
    <p class="lede">{t["lede"]}</p>
  </header>
  <div class="tutorial-grid{" tutorial-grid--mac" if t.get("kind") == "mac" else ""}">
    <div class="tutorial-video">{video}</div>
    <div class="tutorial-steps">
      <h2>Step by step</h2>
      {steps_html(t["steps"], t.get("clip"))}
      {t.get("extra", "")}
    </div>
  </div>
  <aside class="more">
    <h2>More {esc(section)} tutorials</h2>
    <ul class="link-list">{more}</ul>
  </aside>
</article>'''
    ld = [howto_ld(t["title"], t["description"], t["steps"], t.get("clip"))]
    write(path, f'{t["title"]} | TodayFlow {section} tutorial', t["description"], body, ld=ld, og_type="article",
          crumbs=[("TodayFlow", "/"), ("Tutorials", "/tutorials/"), (t["title"], path)])


def md_page(source, path, title, description, crumbs, strip_title=True, rewrite=None):
    text = (REPO / source).read_text()
    if strip_title:
        text = re.sub(r"\A# .*\n", "", text)
    if rewrite:
        text = rewrite(text)
    body_html = markdown.markdown(text, extensions=["tables", "fenced_code", "sane_lists"])
    body_html = re.sub(r'<img alt="([^"]*)" src="images/([^"]+)" ?/?>',
                       lambda m: img(f"/img/docs/{m.group(2)}", m.group(1), "doc-shot"), body_html)
    body = f'<article class="prose wrap"><header class="page-head"><h1>{esc(title.split(" | ")[0])}</h1></header>{body_html}</article>'
    write(path, title, description, body, crumbs=crumbs, og_type="article")


def build():
    if DIST.exists():
        shutil.rmtree(DIST)
    shutil.copytree(PUBLIC, DIST)
    shutil.copy(SRC / "style.css", DIST / "style.css")
    shutil.copy(SRC / "site.js", DIST / "site.js")
    (DIST / "img/docs").mkdir(parents=True, exist_ok=True)
    for p in (REPO / "docs/tutorials/images").glob("*.png"):
        shutil.copy(p, DIST / "img/docs" / p.name)
        shutil.copy(p, PUBLIC / "img/docs" / p.name) if (PUBLIC / "img/docs").exists() else None

    # ---- Home
    faq_html = "".join(f'<details><summary>{esc(q)}</summary><div class="answer">{a}</div></details>' for q, a in FAQ)
    setups_html = "".join(
        f'<li><a class="setup-row" href="/setup/{s["slug"]}/"><span class="setup-name">{esc(s["name"])}</span>'
        f'<span class="setup-what">{s["what"]}</span><span class="setup-need">{esc(s["need"])}</span></a></li>' for s in SETUPS)
    tut_html = "".join(f'<li><a href="/tutorials/iphone/{t["slug"]}/">{esc(t["title"])}</a></li>' for t in IPHONE_TUTORIALS[:5])
    mac_tut_html = "".join(f'<li><a href="/tutorials/mac/{g["slug"]}/">{esc(g["title"])}</a></li>' for g in MAC_GUIDES)
    home_ld = [
        {"@type": "WebSite", "name": "TodayFlow", "url": SITE_URL + "/"},
        {"@type": "SoftwareApplication", "name": "TodayFlow Tasks", "operatingSystem": "iOS 26.0 or later",
         "applicationCategory": "ProductivityApplication", "url": SITE_URL + "/", "downloadUrl": APP_STORE, "installUrl": APP_STORE,
         "description": "Task manager for iPhone that turns screenshots, messages and links into tasks with checklists, read on the device.",
         "offers": {"@type": "Offer", "price": "0", "priceCurrency": "USD"}, "author": {"@type": "Organization", "name": "Miu Labs", "url": "https://miulabs.app"},
         "screenshot": SITE_URL + "/shots/iphone-today-light.jpg"},
        {"@type": "SoftwareApplication", "name": "TodayFlow for Mac", "operatingSystem": "macOS 14 or later",
         "applicationCategory": "ProductivityApplication", "softwareVersion": MAC_VERSION, "url": SITE_URL + "/",
         "downloadUrl": MAC_DMG,
         "description": "Task manager for Mac that turns dropped emails, files, links and tickets into tasks and keeps today's list in a floating panel.",
         "offers": {"@type": "Offer", "price": "0", "priceCurrency": "USD"}, "author": {"@type": "Organization", "name": "Miu Labs", "url": "https://miulabs.app"},
         "screenshot": SITE_URL + "/img/mac/today-1.png"},
        {"@type": "FAQPage", "mainEntity": [{"@type": "Question", "name": q, "acceptedAnswer": {"@type": "Answer", "text": re.sub(r"<[^>]+>", "", a)}} for q, a in FAQ]},
        video_ld("paste-screenshot", "Turn a chat screenshot into a task on iPhone", "TodayFlow reads a pasted screenshot on the iPhone, names the task and lists its to-dos."),
        video_ld("mac-tour", "TodayFlow for Mac in 30 seconds", "Add a task, complete it, open its details, use trays and the calendar in TodayFlow for Mac."),
    ]
    write("/", "TodayFlow Tasks: task manager for Mac and iPhone, on your devices",
          "TodayFlow turns screenshots, emails, messages and links into tasks for today. Free for iPhone and Mac, with on-device AI, Obsidian notes and your own sync server.",
          fill(partial("home.html"), faq=faq_html, setups=setups_html, iphone_tutorials=tut_html, mac_tutorials=mac_tut_html),
          ld=home_ld, priority="1.0", body_class="home")

    # ---- Setups
    rows = "".join(
        f'<li><a class="setup-row" href="/setup/{s["slug"]}/"><span class="setup-name">{esc(s["name"])}</span>'
        f'<span class="setup-what">{s["what"]}</span><span class="setup-need">{esc(s["need"])}</span></a></li>' for s in SETUPS)
    write("/setup/", "Three ways to set up TodayFlow: alone, with Obsidian, with a server",
          "Use TodayFlow on its own with on-device AI, write every task into your Obsidian vault, or sync iPhone and Mac through a server you run. Guides with video.",
          fill(partial("setup-index.html"), setups=rows), crumbs=[("TodayFlow", "/"), ("Setups", "/setup/")], priority="0.9")
    for s in SETUPS:
        path = f'/setup/{s["slug"]}/'
        ld = [howto_ld(s["title"], s["description"], s["steps"], s["clip"])]
        for extra in s.get("more_clips", []):
            ld.append(video_ld(*extra))
        other = "".join(f'<li><a href="/setup/{o["slug"]}/">{esc(o["name"])}</a></li>' for o in SETUPS if o is not s)
        write(path, s["page_title"], s["description"],
              fill(partial(f'setup-{s["slug"]}.html'), steps=steps_html(s["steps"], s["clip"]), other_setups=other),
              ld=ld, og_type="article", crumbs=[("TodayFlow", "/"), ("Setups", "/setup/"), (s["name"], path)], priority="0.8")

    # ---- Tutorials
    li = lambda base, t: (f'<li><a href="{base}{t["slug"]}/"><span class="t-title">{esc(t["title"])}</span>'
                          f'<span class="t-desc">{esc(t["blurb"])}</span></a></li>')
    write("/tutorials/", "TodayFlow tutorials: short videos for iPhone and Mac",
          "Step-by-step TodayFlow tutorials with video: add tasks, paste a screenshot, use trays and the calendar, drop emails on the Mac, set up AI, Obsidian and sync.",
          fill(partial("tutorials.html"),
               iphone="".join(li("/tutorials/iphone/", t) for t in IPHONE_TUTORIALS),
               mac="".join(li("/tutorials/mac/", t) for t in MAC_GUIDES),
               setups="".join(f'<li><a href="/setup/{s["slug"]}/"><span class="t-title">{esc(s["title"])}</span><span class="t-desc">{esc(s["need"])}</span></a></li>' for s in SETUPS)),
          crumbs=[("TodayFlow", "/"), ("Tutorials", "/tutorials/")], priority="0.9")
    for t in IPHONE_TUTORIALS:
        tutorial_page(t, "iPhone", "/tutorials/iphone/", IPHONE_TUTORIALS)

    def fix_links(text):
        text = re.sub(r"\]\(0\d-[a-z-]+\.md\)", lambda m: {
            "](01-getting-started.md)": "](/tutorials/mac/getting-started/)", "](02-contacts.md)": "](/tutorials/mac/contacts/)",
            "](03-jira.md)": "](/tutorials/mac/jira/)", "](04-local-ai.md)": "](/setup/standalone-ai/)",
            "](05-workflows.md)": "](/tutorials/mac/tray-workflows/)", "](06-video.md)": "](/tutorials/)",
            "](07-obsidian.md)": "](/setup/obsidian/)"}.get(m.group(0), m.group(0)), text)
        return text.replace("](README.md)", "](/tutorials/)")
    for g in MAC_GUIDES:
        path = f'/tutorials/mac/{g["slug"]}/'
        if g.get("source"):
            intro = (f'<div class="tutorial-video wide">{clip(g["clip"], g["title"])}</div>' if g.get("clip") else "")
            text = fix_links(re.sub(r"\A# .*\n", "", (REPO / g["source"]).read_text()))
            if g.get("cut_after"):
                text = text.split(g["cut_after"])[0]
            body_html = markdown.markdown(text, extensions=["tables", "fenced_code", "sane_lists"])
            body_html = re.sub(r'<img alt="([^"]*)" src="images/([^"]+)" ?/?>',
                               lambda m: img(f"/img/docs/{m.group(2)}", m.group(1), "doc-shot"), body_html)
            more = "".join(f'<li><a href="/tutorials/mac/{o["slug"]}/">{esc(o["title"])}</a></li>' for o in MAC_GUIDES if o is not g)
            body = (f'<article class="prose wrap"><header class="page-head"><p class="kicker">Mac tutorial</p><h1>{esc(g["title"])}</h1>'
                    f'<p class="lede">{g["lede"]}</p></header>{intro}{body_html}'
                    f'<aside class="more"><h2>More Mac tutorials</h2><ul class="link-list">{more}</ul></aside></article>')
            ld = [video_ld(g["clip"], g["title"], g["description"])] if g.get("clip") else None
            write(path, f'{g["title"]} | TodayFlow Mac tutorial', g["description"], body, ld=ld, og_type="article",
                  crumbs=[("TodayFlow", "/"), ("Tutorials", "/tutorials/"), (g["title"], path)])
        else:
            g = dict(g, kind="mac")
            tutorial_page(g, "Mac", "/tutorials/mac/", MAC_GUIDES)

    # ---- Legal
    md_page("docs/legal/PRIVACY.md", "/privacy/", "Privacy policy | TodayFlow for iPhone and Mac",
            "TodayFlow collects no data: no accounts, no analytics, no ads. Your tasks stay on your devices or on a sync server that you run.",
            [("TodayFlow", "/"), ("Privacy", "/privacy/")])
    md_page("docs/legal/SUPPORT.md", "/support/", "Support and quick answers | TodayFlow for iPhone and Mac",
            "Get help with TodayFlow for iPhone and Mac: quick answers about screenshots, to-dos and sync, and where to report a problem.",
            [("TodayFlow", "/"), ("Support", "/support/")],
            rewrite=lambda t: t.replace("(PRIVACY.md)", "(/privacy/)").replace(
                "(see the server guide in this repository)", "(see the [sync server guide](/setup/sync-server/))"))
    write("/404.html", "Page not found | TodayFlow task manager", "This page does not exist. Go back to the TodayFlow home page, the tutorials or the setup guides to find what you need.",
          '<section class="wrap page-head"><h1>That page is not here</h1><p class="lede">Try the <a href="/">home page</a>, the <a href="/tutorials/">tutorials</a> or the <a href="/setup/">setup guides</a>.</p></section>',
          noindex=True)

    # ---- Sitemap, robots
    urls = "".join(f"<url><loc>{SITE_URL}{p}</loc><lastmod>{TODAY}</lastmod><priority>{pr}</priority></url>" for p, pr in PAGES)
    (DIST / "sitemap.xml").write_text(f'<?xml version="1.0" encoding="UTF-8"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">{urls}</urlset>\n')
    (DIST / "robots.txt").write_text(f"User-agent: *\nAllow: /\n\nSitemap: {SITE_URL}/sitemap.xml\n")
    total = sum(f.stat().st_size for f in DIST.rglob("*") if f.is_file())
    print(f"built {len(PAGES)} pages, {total / 1e6:.1f} MB → {DIST}")


if __name__ == "__main__":
    build()
    if "--serve" in sys.argv:
        os.chdir(DIST)
        subprocess.run([sys.executable, "-m", "http.server", "8931"])
