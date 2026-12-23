#!/usr/bin/env bash
# Bump versionName and increment versionCode in pubspec.yaml consistently for releases.
#
# Usage:
#   ./scripts/bump_version.sh build   # 1.1.0+2 -> 1.1.0+3
#   ./scripts/bump_version.sh patch   # 1.1.0+2 -> 1.1.1+3 (default)
#   ./scripts/bump_version.sh minor   # 1.1.0+2 -> 1.2.0+3
#   ./scripts/bump_version.sh major   # 1.1.0+2 -> 2.0.0+3

set -euo pipefail

KIND="${1:-patch}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PUBSPEC="$REPO_ROOT/pubspec.yaml"

CURRENT="$(grep -E '^version:[[:space:]]*[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+' "$PUBSPEC" | head -n 1 | awk '{print $2}')"
if [[ -z "$CURRENT" ]]; then
  echo "Error: Could not parse 'version: X.Y.Z+N' from $PUBSPEC" >&2
  exit 1
fi

SEMVER="${CURRENT%%+*}"
BUILD="${CURRENT##*+}"
IFS='.' read -r MAJOR MINOR PATCH <<< "$SEMVER"

NEXT_BUILD=$((BUILD + 1))
case "$KIND" in
  build)
    ;;
  patch)
    PATCH=$((PATCH + 1))
    ;;
  minor)
    MINOR=$((MINOR + 1))
    PATCH=0
    ;;
  major)
    MAJOR=$((MAJOR + 1))
    MINOR=0
    PATCH=0
    ;;
  *)
    echo "Usage: $0 [build|patch|minor|major]" >&2
    exit 1
    ;;
esac

NEXT="${MAJOR}.${MINOR}.${PATCH}+${NEXT_BUILD}"
sed -i -E "s/^version:[[:space:]]*${CURRENT//+/\\+}/version: ${NEXT}/" "$PUBSPEC"
echo "Bumped pubspec.yaml version: $CURRENT -> $NEXT"
