#!/bin/bash
# site-address.sh <folder> <repository> <base url> <base path>
# The pages are written for saurabhhbansal/fotos at https://saurabhhbansal.github.io/fotos; this fits them to where they go.
set -euo pipefail
[ -n "$3" ] || { echo "no address"; exit 1; }
url="https://${3#*://}"   # an own domain reports http:// until its certificate is there
find "$1" -name '*.html' -exec sed -i -E "s#https://saurabhhbansal\.github\.io/fotos#$url#g; s#github\.com/saurabhhbansal/fotos#github.com/saurabhhbansal/$2#g; s#\"/fotos/#\"$4/#g" {} +
