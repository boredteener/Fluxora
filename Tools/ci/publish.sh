#!/bin/bash
# Pushes out/ to its own branch, so results can be read without signing in.
set -euo pipefail
cd out
git init -q -b results
git config user.name ci
git config user.email ci@users.noreply.github.com
echo "$GITHUB_SHA" > commit.txt
git add -A
git commit -qm "$1 $GITHUB_SHA"
git push -qf "https://x-access-token:${TOKEN}@github.com/${GITHUB_REPOSITORY}" "results:ci-results/$1"
