#!/bin/bash
# Puts new files of results/ on the branch. Several machines may do it at once, so it tries again.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
git config user.name "Saurabh Bansal"; git config user.email "141325394+saurabhhbansal@users.noreply.github.com"
git add docs/search-model-test/results
git diff --cached --quiet && { echo "nothing new"; exit 0; }
git commit -qm "Search model test: scores of $1 [skip ci]"
url="https://x-access-token:${TOKEN}@github.com/${GITHUB_REPOSITORY}"
for i in 1 2 3 4 5 6 7 8; do
  git fetch -q "$url" claude/search-model-test && git rebase -q FETCH_HEAD && git push -q "$url" HEAD:claude/search-model-test && exit 0
  sleep $((RANDOM % 15 + 3))
done
exit 1
