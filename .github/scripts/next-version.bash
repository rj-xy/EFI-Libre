#!/usr/bin/env bash
# Print the next release version (no leading "v").
# Rule: the latest vX.Y.Z tag with its patch number + 1, starting at the version in cli/pyproject.toml.
# To start a new minor or major series, raise `version` in cli/pyproject.toml:
# when it is higher than that, it wins (for example 1.1.0 after v1.0.7).
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
base="$(sed -n 's/^version = "\([0-9]*\.[0-9]*\.[0-9]*\)"$/\1/p' "$root/cli/pyproject.toml")"
[[ -n "$base" ]] || { echo "🔴 no X.Y.Z version in cli/pyproject.toml" >&2; exit 1; }

latest="$(git tag --list 'v[0-9]*.[0-9]*.[0-9]*' | sed 's/^v//' | sort -V | tail -n 1)"
if [[ -z "$latest" ]]; then
  next="$base"
else
  IFS=. read -r major minor patch <<<"$latest"
  next="$major.$minor.$((patch + 1))"
fi

# The higher of the two.
printf '%s\n%s\n' "$next" "$base" | sort -V | tail -n 1
