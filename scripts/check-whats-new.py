#!/usr/bin/env python3
"""The page "What's New in Fotos" (Resources/whats-new.json): the version being built has its entry, and the entries stay short."""
import json, re, sys

bad = []
news = json.load(open('Resources/whats-new.json', encoding='utf-8'))
build = int(re.search(r'CURRENT_PROJECT_VERSION: "(\d+)"', open('project.yml', encoding='utf-8').read())[1])
builds = [v['build'] for v in news]
if builds[0] != build: bad.append(f'the newest entry is for build {builds[0]}, the app is build {build}: add one, in words for everyone')
if builds != sorted(set(builds), reverse=True): bad.append('the newest version comes first, each once')
for v in news:
    if not 1 <= len(v['items']) <= 4: bad.append(f"{v['name']}: one to four things, not {len(v['items'])}")
    for i in v['items']:
        if set(i) != {'icon', 'title', 'text'} or not all(i.values()): bad.append(f"{v['name']}: every item has an icon, a title and a text")
        elif len(i['title']) > 34 or len(i['text']) > 110: bad.append(f"too long: {i['title']} ({len(i['title'])}, {len(i['text'])})")
print('\n'.join(bad) or "What's New: ok")
sys.exit(1 if bad else 0)
