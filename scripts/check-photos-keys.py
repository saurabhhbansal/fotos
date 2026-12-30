#!/usr/bin/env python3
"""Photos is asked only in the ways Apple documents. Fails for every `value(forKey:)` (and its relatives) in the app that is not listed
here: on objects of Photos such keys are undocumented, and can stop working with any version of iOS."""
import glob, re, sys

# file: keys that are documented, or belong to an object that is not from Photos
allowed = {
    'App/Editor/EditRenderer.swift': {'"inputAmount"', '"inputShadowAmount"', 'kCIInputImageKey'},   # Core Image filters, documented
    'App/Core/Diagnostics.swift': {'key'},                                        # walks a MetricKit report
}
call = re.compile(r'\b(?:value|setValue|mutableArrayValue|mutableSetValue)\((?:[^()]*, )?for(?:Undefined)?Key(?:Path)?: ([^)]*)\)|#selector\(NSObject\.value|NSSelectorFromString\(([^)]*)\)')

def problems(path, text):
    for n, line in enumerate(text.split('\n'), 1):
        code = re.sub(r'(^|\s)//.*', '', line)
        for m in call.finditer(code):
            key = (m.group(1) or m.group(2) or '').strip()
            if key not in allowed.get(path, ()): yield f'{path}:{n}: {m.group(0)}'

# the check itself
assert list(problems('x', 'let n = a.value(forKey: "filename") as? String'))
assert list(problems('x', 'r.setValue(1, forKey: "fileSize")'))
assert not list(problems('x', '    // a.value(forKey: "filename")'))
assert not list(problems('App/Core/Diagnostics.swift', 'now.value(forKey: key)'))

if __name__ == '__main__':
    bad = [p for d in ('App', 'Share', 'Shared', 'Widget') for f in sorted(glob.glob(d + '/**/*.swift', recursive=True))
           for p in problems(f, open(f).read())]
    for p in bad: print(p)
    if bad: sys.exit('Undocumented key? Use the documented property, or list the key in scripts/check-photos-keys.py with the reason.')
    print('Only documented ways to ask Photos: ok')
