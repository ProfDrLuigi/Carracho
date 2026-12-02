#!/usr/bin/env python3
from __future__ import annotations

import argparse
import html
import re
from pathlib import Path

CLIENT_RELEASES_URL = "https://github.com/ProfDrLuigi/Carracho/releases"
SERVER_RELEASES_URL = "https://github.com/ProfDrLuigi/Carracho-Server/releases"
SERVER_REPO_URL = "https://github.com/ProfDrLuigi/Carracho-Server"


def inline(text: str) -> str:
    placeholders: list[str] = []

    def stash(value: str) -> str:
        placeholders.append(value)
        return f"@@HTML{len(placeholders)-1}@@"

    text = re.sub(
        r"\[([^\]]+)\]\(([^)]+)\)",
        lambda m: stash(f'<a href="{html.escape(m.group(2), quote=True)}">{html.escape(m.group(1))}</a>'),
        text,
    )
    text = re.sub(
        r"`([^`]+)`",
        lambda m: stash(f"<code>{html.escape(m.group(1))}</code>"),
        text,
    )
    text = re.sub(
        r"\*\*([^*]+)\*\*",
        lambda m: stash(f"<strong>{html.escape(m.group(1))}</strong>"),
        text,
    )
    escaped = html.escape(text)
    for index, value in enumerate(placeholders):
        escaped = escaped.replace(f"@@HTML{index}@@", value)
    return escaped


def markdown_to_body(markdown: str) -> str:
    lines = markdown.splitlines()
    out: list[str] = []
    paragraph: list[str] = []
    in_list = False
    in_code = False
    code_lines: list[str] = []

    def flush_paragraph() -> None:
        nonlocal paragraph
        if paragraph:
            out.append(f"<p>{inline(' '.join(x.strip() for x in paragraph))}</p>")
            paragraph = []

    def close_list() -> None:
        nonlocal in_list
        if in_list:
            out.append("</ul>")
            in_list = False

    for line in lines:
        if line.startswith("```"):
            flush_paragraph()
            close_list()
            if in_code:
                out.append("<pre><code>" + html.escape("\n".join(code_lines)) + "</code></pre>")
                code_lines = []
                in_code = False
            else:
                in_code = True
            continue
        if in_code:
            code_lines.append(line)
            continue
        if not line.strip():
            flush_paragraph()
            close_list()
            continue
        heading = re.match(r"^(#{1,3})\s+(.+)$", line)
        if heading:
            flush_paragraph()
            close_list()
            level = len(heading.group(1))
            out.append(f"<h{level}>{inline(heading.group(2))}</h{level}>")
            continue
        bullet = re.match(r"^-\s+(.+)$", line)
        if bullet:
            flush_paragraph()
            if not in_list:
                out.append("<ul>")
                in_list = True
            out.append(f"<li>{inline(bullet.group(1))}</li>")
            continue
        paragraph.append(line)

    flush_paragraph()
    close_list()
    if in_code:
        out.append("<pre><code>" + html.escape("\n".join(code_lines)) + "</code></pre>")
    return "\n".join(out)


def standalone_html(
    title: str,
    markdown: str,
    download_links: tuple[tuple[str, str], ...] = (),
) -> str:
    body = markdown_to_body(markdown)
    # Notes originate in the repository root, but rendered HTML lives under
    # docs/releases/. Link older notes to their generated release page instead
    # of a nonexistent README_*.md file in that directory.
    body = re.sub(r'href="README_(\d+\.\d+\.\d+)\.md"', r'href="\1.html"', body)
    downloads = ""
    if download_links:
        links = " ".join(
            f'<a class="button button-secondary" href="{html.escape(url, quote=True)}" '
            f'rel="noreferrer">{html.escape(label)}</a>'
            for label, url in download_links
        )
        downloads = f'<nav class="release-downloads" aria-label="Downloads">{links}</nav>'
    return f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="dark">
  <title>{html.escape(title)}</title>
  <link rel="stylesheet" href="../styles.css">
  <style>
    .release-page {{ width:min(calc(100% - 40px), 900px); margin:0 auto; padding:72px 0 110px; }}
    .release-page h1 {{ font-size:clamp(2.8rem,7vw,5rem); margin-bottom:28px; }}
    .release-page h2 {{ margin-top:54px; font-size:2rem; }}
    .release-page h3 {{ margin-top:34px; }}
    .release-page p, .release-page li {{ color:var(--muted-strong); }}
    .release-page code {{ padding:.12em .38em; border-radius:6px; background:rgba(255,255,255,.07); }}
    .release-page pre {{ margin:22px 0; border:1px solid var(--line); border-radius:16px; background:#070b12; }}
    .release-back {{ display:inline-flex; margin-bottom:34px; color:var(--orange-2); text-decoration:none; font-weight:700; }}
    .release-downloads {{ display:flex; flex-wrap:wrap; gap:12px; margin:0 0 36px; }}
  </style>
</head>
<body>
  <main class="release-page">
    <a class="release-back" href="../">← Carracho</a>
    {downloads}
{body}
  </main>
</body>
</html>
"""



def highlights(markdown: str) -> list[str]:
    highlights_md = section(markdown, "Highlights")
    return [line[2:].strip() for line in highlights_md.splitlines() if line.startswith("- ")]

def intro_summary(markdown: str) -> str:
    lines = markdown.splitlines()
    paragraph: list[str] = []
    started = False
    for line in lines:
        if line.startswith("# "):
            started = True
            continue
        if not started:
            continue
        if line.startswith("#"):
            break
        if not line.strip():
            if paragraph:
                break
            continue
        paragraph.append(line.strip())
    text = " ".join(paragraph)
    text = re.sub(r"\*\*([^*]+)\*\*", r"\1", text)
    text = re.sub(r"`([^`]+)`", r"\1", text)
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)
    return text


def section(markdown: str, heading: str) -> str:
    pattern = re.compile(rf"^##\s+{re.escape(heading)}\s*$", re.M)
    match = pattern.search(markdown)
    if not match:
        raise SystemExit(f"Missing release-notes section: ## {heading}")
    start = match.start()
    next_heading = re.search(r"^##\s+", markdown[match.end():], re.M)
    end = match.end() + next_heading.start() if next_heading else len(markdown)
    return markdown[start:end].strip() + "\n"


def first_paragraph_after(lines: list[str], start: int) -> str:
    paragraph: list[str] = []
    for line in lines[start:]:
        if line.startswith("### ") or line.startswith("## "):
            break
        if not line.strip():
            if paragraph:
                break
            continue
        if line.startswith("- "):
            continue
        paragraph.append(line.strip())
    return " ".join(paragraph)



def ensure_client_changelog(path: Path, version: str, build: str, client_markdown: str) -> None:
    content = path.read_text()
    lines = client_markdown.splitlines()
    items: list[str] = [
        f'                <li>Updated the macOS client to version {html.escape(version)} (build {html.escape(build)}).</li>'
    ]
    for index, line in enumerate(lines):
        if not line.startswith("### "):
            continue
        title = line[4:].strip()
        paragraph = first_paragraph_after(lines, index + 1)
        if not paragraph:
            continue
        cleaned = re.sub(r"\*\*([^*]+)\*\*", r"\1", paragraph)
        cleaned = re.sub(r"`([^`]+)`", r"\1", cleaned)
        items.append(
            "                <li><strong>"
            + html.escape(title)
            + "</strong> — "
            + html.escape(cleaned)
            + "</li>"
        )

    block = (
        f'        <p><span class="header" lang="en">New in {html.escape(version)}</span></p>\n'
        "        <ul>\n"
        '            <span class="newstext">\n'
        + "\n".join(items)
        + "\n"
        "        </ul></span>\n\n"
    )
    existing = re.search(
        r'\s*<p><span class="header" lang="en">New in '
        + re.escape(version)
        + r'</span></p>.*?</ul></span>\s*',
        content,
        re.S,
    )
    if existing:
        # Release publication runs this generator again even if the changelog was already
        # prepared. Never silently discard detailed changes when the source is malformed.
        previous_items = len(re.findall(r"<li(?:\s[^>]*)?>", existing.group(0)))
        if previous_items > len(items):
            raise SystemExit(
                f"Refusing to replace {previous_items} existing Client {version} changelog items "
                f"with only {len(items)} generated items. Check the ## Carracho Client {version} "
                "section and its ### feature headings in the release notes."
            )
        tail = content[existing.end() :].lstrip()
        content = content[: existing.start()] + "\n" + block + "        " + tail
    else:
        anchor = re.search(r'\s*<p><span class="header" lang="en">New in [^<]+</span></p>', content)
        if not anchor:
            raise SystemExit(f"Could not find release block anchor in {path}")
        content = content[:anchor.start()] + "\n" + block + content[anchor.start():]
    path.write_text(content)


def ensure_server_changelog(path: Path, version: str, build: str, server_markdown: str) -> None:
    content = path.read_text()
    lines = server_markdown.splitlines()
    items: list[str] = [
        f'                <li>Updated Carracho Server for macOS to version {html.escape(version)} (build {html.escape(build)}).</li>'
    ]
    for index, line in enumerate(lines):
        if not line.startswith("### "):
            continue
        title = line[4:].strip()
        paragraph = first_paragraph_after(lines, index + 1)
        if not paragraph:
            continue
        cleaned = re.sub(r"\*\*([^*]+)\*\*", r"\1", paragraph)
        cleaned = re.sub(r"`([^`]+)`", r"\1", cleaned)
        items.append(
            "                <li><strong>"
            + html.escape(title)
            + "</strong> — "
            + html.escape(cleaned)
            + "</li>"
        )

    block = (
        f'        <p><span class="header" lang="en">New in {html.escape(version)}</span></p>\n'
        "        <ul>\n"
        '            <span class="newstext">\n'
        + "\n".join(items)
        + "\n"
        "        </ul></span>\n\n"
    )
    existing = re.search(
        r'\s*<p><span class="header" lang="en">New in '
        + re.escape(version)
        + r'</span></p>.*?</ul></span>\s*',
        content,
        re.S,
    )
    if existing:
        tail = content[existing.end() :].lstrip()
        content = content[: existing.start()] + "\n" + block + "        " + tail
    else:
        anchor = re.search(r'\s*<p><span class="header" lang="en">New in [^<]+</span></p>', content)
        if not anchor:
            raise SystemExit(f"Could not find release block anchor in {path}")
        content = content[:anchor.start()] + "\n" + block + content[anchor.start():]
    path.write_text(content)


def update_homepage(
    path: Path,
    release_version: str,
    client_version: str,
    client_build: str,
    server_version: str,
    server_build: str,
    summary: str,
    release_highlights: list[str],
    client_minimum_macos: str = "10.15",
) -> None:
    content = path.read_text()
    content = re.sub(
        r"Carracho(?:\s+release)?\s+[^·<]+\s+·\s+macOS [0-9.]+\+",
        f"Carracho release {release_version} · macOS {client_minimum_macos}+",
        content,
        count=1,
    )
    content = re.sub(
        r"<strong>[^<]+</strong><span>Current release</span>",
        f"<strong>{release_version}</strong><span>Current release</span>",
        content,
        count=1,
    )
    content = re.sub(
        r"<strong>[^<]+</strong><span>(?:Current build|Client / Server builds)</span>",
        f"<strong>{client_build} / {server_build}</strong><span>Client / Server builds</span>",
        content,
        count=1,
    )
    content = re.sub(
        r'(<section id="whats-new".*?<div class="eyebrow">What\'s new in )[^<]+',
        lambda m: m.group(1) + release_version,
        content,
        count=1,
        flags=re.S,
    )
    start_marker = "<!-- RELEASE_HIGHLIGHTS_START -->"
    end_marker = "<!-- RELEASE_HIGHLIGHTS_END -->"
    if start_marker not in content or end_marker not in content:
        raise SystemExit(f"Could not find release highlight markers in {path}")
    rendered_highlights = "\n".join(
        f"          <li>{inline(item)}</li>" for item in release_highlights
    )
    start = content.index(start_marker) + len(start_marker)
    end = content.index(end_marker, start)
    content = content[:start] + "\n" + rendered_highlights + "\n          " + content[end:]

    release_match = re.search(
        r'(<section id="release".*?<h2>)Carracho\s+[^<]+(</h2>\s*<p>)(.*?)(</p>)(.*?<a class="button button-primary"[^>]*>)(?:Get|Download)\s+[^<]+(</a>)(.*?<a class="text-link" href=")[^"]+(")',
        content,
        re.S,
    )
    if not release_match:
        raise SystemExit(f"Could not update release card in {path}")

    product_line = ""
    if client_version != server_version or client_build != server_build:
        product_line = (
            f" Client {client_version} (build {client_build}) · "
            f"Server {server_version} (build {server_build})."
        )
    replacement = (
        release_match.group(1)
        + f"Carracho release {release_version}"
        + release_match.group(2)
        + "\n            "
        + html.escape(summary)
        + html.escape(product_line)
        + "\n          "
        + release_match.group(4)
        + release_match.group(5)
        + f"Download Client {client_version}"
        + release_match.group(6)
        + release_match.group(7)
        + f"releases/{release_version}.html"
        + release_match.group(8)
    )
    content = content[: release_match.start()] + replacement + content[release_match.end() :]
    # Keep the Server version visible even when the independent Server release
    # number no longer matches the Client/documentation release number.
    server_button_pattern = (
        rf'(<a class="button button-secondary" href="{re.escape(SERVER_RELEASES_URL)}"'
        rf' rel="noreferrer">)Download Server [^<]+(</a>)'
    )
    if re.search(server_button_pattern, content):
        content = re.sub(server_button_pattern,
                         lambda m: m.group(1) + f"Download Server {server_version}" + m.group(2),
                         content, count=1)
    path.write_text(content)


def update_server_landing(path: Path, version: str, build: str) -> None:
    """Keep legacy Sparkle feed in Carracho but explain independent Server downloads."""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="theme-color" content="#0a101d">
  <meta name="description" content="Carracho Server downloads and release notes for macOS and Linux.">
  <title>Carracho Server | Downloads</title>
  <link rel="icon" href="../assets/carracho-server-icon.png" type="image/png">
  <link rel="stylesheet" href="../styles.css">
  <style>
    .server-downloads {{ max-width:850px; margin:0 auto; padding:84px 22px 100px; }}
    .server-downloads h1 {{ font-size:clamp(2.5rem,6vw,4rem); margin:24px 0; }}
    .server-downloads p {{ color:var(--muted-strong); line-height:1.7; }}
    .server-downloads .links {{ display:flex; flex-wrap:wrap; gap:12px; margin:28px 0; }}
    .server-downloads h2 {{ margin-top:54px; }}
    .server-downloads a:not(.button) {{ color:var(--orange-2); }}
  </style>
</head>
<body>
  <main class="server-downloads">
    <a href="../">← Carracho home</a>
    <h1>Carracho Server</h1>
    <p>Download Server releases separately from the macOS Client. The Server
       application and background service share a version number, but their source
       code still lives in the main Carracho project.</p>
    <p><strong>Latest prepared Server version: {html.escape(version)} (build {html.escape(build)})</strong></p>
    <div class="links">
      <a class="button button-primary" href="{SERVER_RELEASES_URL}" rel="noreferrer">Server downloads on GitHub</a>
      <a class="button button-secondary" href="../releases/Carracho-Server-{html.escape(version,quote=True)}.html">Server {html.escape(version)} release notes</a>
    </div>
    <h2>Separate repositories</h2>
    <p><a href="{SERVER_REPO_URL}" rel="noreferrer">Carracho-Server</a> holds the Server release ZIP files and
       Server-only changelog. The <a href="https://github.com/ProfDrLuigi/Carracho" rel="noreferrer">Carracho source repository</a>
       contains the shared Xcode project, Server source code and Client downloads.</p>
    <h2>Automatic updates</h2>
    <p>Already installed Carracho Servers continue to use the existing
       <a href="appcast.xml">Sparkle update feed</a>. New Server ZIPs are published
       in the separate Carracho-Server repository while this feed address stays in place.
       Historical signed archive URLs are preserved.</p>
    <p>Before updating, back up the Server database. After updating the macOS
       Server application, also update the installed daemon using
       <strong>System Service → Update Now</strong>.</p>
    <p><a href="../">Back to Carracho home</a></p>
  </main>
</body>
</html>
""")


def update_root_readme(
    path: Path,
    release_version: str,
    client_version: str,
    client_build: str,
    server_version: str,
    server_build: str,
    summary: str,
) -> None:
    content = path.read_text()
    start = content.find("### Current release:")
    if start < 0:
        raise SystemExit(f"Could not find current release block in {path}")
    end = content.find("\n## At a glance", start)
    if end < 0:
        raise SystemExit(f"Could not find end of current release block in {path}")
    replacement = (
        f"### Current release: {release_version}\n\n"
        + summary
        + "\n\n"
        + f"- Client: **{client_version} (build {client_build})**\n"
        + f"- Server: **{server_version} (build {server_build})**\n\n"
        + f"The full release notes are available in [`README_{release_version}.md`](README_{release_version}.md).\n"
    )
    path.write_text(content[:start] + replacement + content[end:])

def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--release-version", required=True)
    parser.add_argument("--client-version", required=True)
    parser.add_argument("--client-build", required=True)
    parser.add_argument("--client-minimum-macos", default="10.15")
    parser.add_argument("--server-version", required=True)
    parser.add_argument("--server-build", required=True)
    parser.add_argument("--notes", type=Path, required=True)
    parser.add_argument("--client-changelog", type=Path, required=True)
    parser.add_argument("--server-changelog", type=Path, required=True)
    parser.add_argument("--docs-index", type=Path, required=True)
    parser.add_argument("--docs-releases", type=Path, required=True)
    parser.add_argument("--root-readme", type=Path, required=True)
    args = parser.parse_args()

    markdown = args.notes.read_text()
    expected_title = f"# Carracho {args.release_version}"
    if expected_title not in markdown:
        raise SystemExit(f"{args.notes} does not describe Carracho release {args.release_version}")

    client_md = section(markdown, f"Carracho Client {args.client_version}")
    server_md = section(markdown, f"Carracho Server {args.server_version}")
    # A stray ## inside the Client section truncates release notes, silently producing
    # a changelog containing only the version number. All feature headings must be ###.
    after_client = markdown.split(f"## Carracho Client {args.client_version}", 1)[1]
    next_section = re.search(r"^##\s+(.+)$", after_client, re.M)
    if not next_section or next_section.group(1).strip() != f"Carracho Server {args.server_version}":
        raise SystemExit(
            f"Expected ## Carracho Server {args.server_version} immediately after the "
            f"Client release section, but found ## {next_section.group(1) if next_section else '(none)'}. "
            "Use ### for individual Client features."
        )
    # Validate and update the changelog BEFORE touching generated website pages.
    # A malformed or incomplete release-notes section must abort the publish
    # without truncating either the changelog or already-rendered pages.
    ensure_client_changelog(
        args.client_changelog, args.client_version, args.client_build, client_md
    )
    ensure_server_changelog(
        args.server_changelog, args.server_version, args.server_build, server_md
    )

    args.docs_releases.mkdir(parents=True, exist_ok=True)
    (args.docs_releases / f"{args.release_version}.html").write_text(
        standalone_html(
            f"Carracho release {args.release_version}", markdown,
            (("Client downloads", CLIENT_RELEASES_URL), ("Server downloads", SERVER_RELEASES_URL)),
        )
    )
    (args.docs_releases / f"Carracho-Client-{args.client_version}.html").write_text(
        standalone_html(f"Carracho Client {args.client_version}", client_md,
                        (("Client downloads", CLIENT_RELEASES_URL),))
    )
    (args.docs_releases / f"Carracho-Server-{args.server_version}.html").write_text(
        standalone_html(f"Carracho Server {args.server_version}", server_md,
                        (("Server downloads", SERVER_RELEASES_URL),))
    )

    update_server_landing(args.docs_index.parent / "server" / "index.html",
                          args.server_version, args.server_build)

    summary = intro_summary(markdown)
    update_homepage(
        args.docs_index,
        args.release_version,
        args.client_version,
        args.client_build,
        args.server_version,
        args.server_build,
        summary,
        highlights(markdown),
        args.client_minimum_macos,
    )
    update_root_readme(
        args.root_readme,
        args.release_version,
        args.client_version,
        args.client_build,
        args.server_version,
        args.server_build,
        summary,
    )


if __name__ == "__main__":
    main()
