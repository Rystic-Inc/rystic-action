#!/usr/bin/env bash
# Fails when an input of action.yml has no row in the README's inputs table.
set -euo pipefail
cd "$(dirname "$0")/.."
names=$(awk '/^inputs:/ { f = 1; next } /^[^ #]/ { f = 0 } f && /^  [a-z-]+:$/ { sub(/:$/, ""); print $1 }' action.yml)
[ -n "$names" ] || { echo "::error::found no inputs in action.yml"; exit 1; }
missing=0
for name in $names; do
  if ! grep -qF "| \`$name\` |" README.md; then
    echo "::error::README.md has no row for the input $name"
    missing=1
  fi
done
exit "$missing"
