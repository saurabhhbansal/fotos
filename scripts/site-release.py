#!/usr/bin/env python3
"""site-release.py <releases.json> <folder>: the website's Download links lead to the newest version.

releases.json is GitHub's list of releases, newest first. The first one with an .ipa counts, also a pre-release
(GitHub's own /releases/latest leaves those out). Without one the links stay on the list of releases."""
import json, pathlib, re, sys

releases = json.load(open(sys.argv[1]))
found = next(((r["tag_name"], a["browser_download_url"]) for r in releases if not r["draft"]
              for a in r["assets"] if a["name"].endswith(".ipa")), None)
if not found:
    print("no release with an .ipa: links unchanged")
    sys.exit()
tag, url = found
if not re.fullmatch(r"v?[\w.-]+", tag) or not re.fullmatch(r"https://github\.com/[\w.-]+/[\w.-]+/releases/download/[\w.%/-]+\.ipa", url):
    sys.exit("unexpected tag or address")
links = 0
for page in pathlib.Path(sys.argv[2]).rglob("*.html"):
    text = page.read_text()
    text, n = re.subn(r'(<a [^>]*data-download[^>]*href=")[^"]*(")', lambda m: m[1] + url + m[2], text)
    text = text.replace("<span data-version></span>", f"<span data-version>Version {tag.removeprefix('v')}. </span>")
    page.write_text(text)
    links += n
print(f"{links} links lead to {tag}")
