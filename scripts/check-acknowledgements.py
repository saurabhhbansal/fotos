#!/usr/bin/env python3
"""The page Acknowledgements (Resources/acknowledgements.json): every model scripts/*-model.sh puts into the app has an entry, and every
open licence its text."""
import glob, json, re, sys

d = json.load(open('Resources/acknowledgements.json', encoding='utf-8'))
bad = []
named = {p.get('file') for p in d['projects']}
models = set(re.findall(r'App/Models/(\w+)\.mlpackage', open('.github/workflows/build.yml', encoding='utf-8').read())) - {'CLIPText'}   # with CLIPImage
bad += [f'{m}: no entry' for m in sorted(models - named)]
for p in d['projects']:
    if not all(p.get(k) for k in ('name', 'use', 'notice', 'license')): bad.append(f"{p.get('name')}: name, use, notice and license are needed")
    if p['license'] not in d['texts'] and not p['license'].startswith('Apple'): bad.append(f"{p['name']}: the text of {p['license']} is missing")
print('\n'.join(bad) or 'Acknowledgements: ok')
sys.exit(1 if bad else 0)
