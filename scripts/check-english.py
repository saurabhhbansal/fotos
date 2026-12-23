#!/usr/bin/env python3
"""The app is English only. Fails when a string catalog holds another language, an entry has no English text, or a text in
the code that looks German would be shown as it is (its key is in no catalog)."""
import glob, json, re, sys

bad = []
keys = set()
norm = lambda k: re.sub(r'%()(lld|ld|d|@|lf|f|\.\d+f|u|llu)', '%', k).replace('%%', '%')
german = re.compile(r'[äöüßÄÖÜ„]|\b(und|oder|nicht|kein|keine|der|das|den|dem|ein|eine|einen|von|vom|mit|für|zu|zum|zur|auf|aus|bei|nach|wird|werden|ist|sind|'
                    r'Bild|Bilder|Alben|Suche|Suchen|Fertig|Abbrechen|Sichern|Teilen|Bearbeiten|Auswählen|Objekt|Objekte|Mehr|Heute|Gestern|Ort|Orte|Datum|Zeit|'
                    r'Datei|Alle|Neue|Neuer|Neues|Fehler|Personen|Reise|Reisen|Erinnerungen|Sammlung|Papierkorb|Ausgeblendet|Uhr|Tage|Monat|Jahr|Woche|Laden|Weiter)\b')

def values(o):
    if isinstance(o, dict):
        for k, v in o.items():
            if k in ('value', 'values'): yield from ([v] if isinstance(v, str) else v)
            else: yield from values(v)

def literals(src):
    i, n = 0, len(src)
    while i < n:
        if src.startswith('//', i): j = src.find('\n', i); i = n if j < 0 else j; continue
        if src.startswith('/*', i): i = src.find('*/', i) + 2; continue
        if src[i] != '"': i += 1; continue
        multi, start, out = src.startswith('"""', i), i, ''
        i += 3 if multi else 1
        while i < n:
            if src.startswith('\\(', i):
                depth, i = 0, i + 1
                while True:
                    c = src[i]
                    if c == '"':
                        i += 1
                        while src[i] != '"': i += 2 if src[i] == '\\' else 1
                    depth += (c == '(') - (c == ')')
                    i += 1
                    if depth == 0: break
                out += '%'; continue
            if src[i] == '\\': out += {'n': '\n'}.get(src[i + 1], src[i + 1]); i += 2; continue
            if multi and src.startswith('"""', i): i += 3; break
            if not multi and src[i] == '"': i += 1; break
            out += src[i]; i += 1
        yield start, out

for f in glob.glob('**/*.xcstrings', recursive=True):
    d = json.load(open(f))
    if d['sourceLanguage'] != 'en': bad.append(f'{f}: source language {d["sourceLanguage"]}')
    for k, v in d['strings'].items():
        keys.add(norm(k))
        if re.search(r'%\d+\$', k): bad.append(f'{f}: {k[:60]!r}: a key has no positions (iOS would not find it)')
        l = v.get('localizations', {})
        if set(l) - {'en'}: bad.append(f'{f}: {k[:60]!r} in {sorted(set(l) - {"en"})}')
        shown = list(values(l.get('en', {}))) or [k]
        bad += [f'{f}: {k[:60]!r} shows {t[:60]!r}' for t in shown if german.search(t)]

shows = re.compile(r'(localized: |LocalizedStringResource\(|: LocalizedStringResource = |requestValueDialog: |toast\(|jobName = .*|'
                   r'\b(Text|Button|Label|Toggle|Section|Picker|TextField|SecureField|navigationTitle|Menu|LabeledContent|Stepper|alert|confirmationDialog|accessibilityLabel|'
                   r'ContentUnavailableView|IntentDescription)\((title: )?)$')
for f in sorted(sum((glob.glob(p + '/**/*.swift', recursive=True) for p in ('App', 'Share', 'Shared', 'Widget')), [])):
    src = open(f).read()
    for p, t in literals(src):
        before = src[max(0, p - 80):p].split('\n')[-1]
        if not shows.search(before) or not german.search(t): continue
        plain = re.search(r'(toast\(|jobName = .*)$', before)    # a plain String: no catalog is asked
        if plain or norm(t) not in keys: bad.append(f'{f}:{src.count(chr(10), 0, p) + 1}: {t[:70]!r}')

if re.search(r'CFBundleLocalizations: \[(?!en\])', open('project.yml').read()) or 'developmentLanguage: en' not in open('project.yml').read(): bad.append('project.yml: languages')
print('\n'.join(bad) or 'English only: ok')
sys.exit(bool(bad))
