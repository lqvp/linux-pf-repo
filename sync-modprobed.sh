#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

modprobed-db store
cp "${HOME}/.local/share/modprobed-db/modprobed.db" ./modprobed.db

if git diff --quiet modprobed.db; then
  echo "modprobed.db has no changes."
  exit 0
fi

echo "Updated modprobed.db:"
git diff --stat modprobed.db

git add modprobed.db
git commit -m "Update modprobed.db ($(wc -l < modprobed.db) modules)"
git push
echo "Pushed! GitHub Actions will rebuild linux-pf automatically."
