#!/usr/bin/env python3
"""On an iPad the app says "iPad" where it says "iPhone" elsewhere: writes the iPad wording of every text that is shown into
the string catalog (`variations.device.ipad`). Run it after adding a text with "iPhone"; `--check` fails if one is missing."""
import glob, json, re, sys

CATALOG = 'Resources/Localizable.xcstrings'
# read by assistants, by tests or by nobody
SKIP = ('App/Testing/', 'App/MCP/AgentTools', 'App/MCP/AgentApply', 'App/MCP/AgentOriginals', 'App/MCP/AgentDuplicates')
NUMBER = re.compile(r'^(n|r\.waiting|r\.notRestored|r\.removed|r\.report\.removed|p\.waiting|p\.done|p\.total|p\.assets\.count|\$0)$')

def keys():
    for f in sorted(glob.glob('App/**/*.swift', recursive=True) + glob.glob('Shared/**/*.swift', recursive=True)):
        if f.startswith(SKIP): continue
        for line in open(f):
            code = line.split('//')[0] if '"' not in line.split('//')[0] else line
            if 'Log.note' in code or 'PerfLog' in code or 'iPhone' not in code or code.strip().startswith('//'): continue
            for t in re.findall(r'"((?:[^"\\]|\\\((?:[^()]|\([^()]*(?:\([^()]*\)[^()]*)*\))*\)|\\.)*)"', code):
                if 'iPhone' not in t or '<iPhone>' in t or t == 'iPhone' or 'local copy on' in t: continue
                yield re.sub(r'\\\(((?:[^()]|\([^()]*(?:\([^()]*\)[^()]*)*\))*)\)', lambda m: '%lld' if NUMBER.match(m[1]) else '%@', t).replace('\\n', '\n')

data = json.load(open(CATALOG))
strings, missing = data['strings'], []
unit = lambda t: {'stringUnit': {'state': 'translated', 'value': t}}
for k in list(keys()):
    if k not in strings: strings[k] = {'extractionState': 'manual', 'localizations': {'en': unit(k)}}
for k, v in strings.items():
    en = v.get('localizations', {}).get('en', {})
    text = en.get('stringUnit', {}).get('value')
    if text and 'iPhone' in text:
        missing.append(k)
        v['localizations']['en'] = {'variations': {'device': {'ipad': unit(text.replace('iPhone', 'iPad')), 'other': unit(text)}}}
if '--check' in sys.argv:
    print('\n'.join('no iPad wording: ' + k for k in missing) or 'iPad wording: ok')
    sys.exit(bool(missing))
open(CATALOG, 'w').write(json.dumps(data, ensure_ascii=False, indent=2) + '\n')
print(len(missing), 'texts got an iPad wording')
