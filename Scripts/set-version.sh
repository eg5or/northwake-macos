#!/usr/bin/env bash
# Sets the app version everywhere it is baked in.
#
# The VERSION file at the repository root is the single source of truth: this
# script writes it and updates Config/Version.xcconfig, so the Xcode project
# and the release tag always agree.
#
# Usage: Scripts/set-version.sh 1.3.0
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT}"

if [[ $# -ne 1 || ! "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "usage: Scripts/set-version.sh <major.minor.patch>" >&2
  exit 1
fi
VERSION="$1"

# Check both tracked outputs before touching either one.
if [[ -L Config ]]; then
  echo "Expected the project Config directory." >&2
  exit 1
fi
for file in VERSION Config/Version.xcconfig; do
  if [[ ! -f "$file" || -L "$file" || ! -w "$file" ]]; then
    echo "Expected a writable regular file at $file" >&2
    exit 1
  fi
done

echo "${VERSION}" > VERSION
cat > Config/Version.xcconfig <<EOF
// Single source of truth for the app version (synced with VERSION by Scripts/set-version.sh).
MARKETING_VERSION = ${VERSION}
CURRENT_PROJECT_VERSION = ${VERSION}
EOF

echo "Version set to ${VERSION}: VERSION, Config/Version.xcconfig"
echo
echo "Add a ## [${VERSION}] section to CHANGELOG.md and merge the changes into main."
echo "The Release workflow creates v${VERSION} itself. An existing tag blocks the run."
echo "For a preview, run Scripts/release.sh ${VERSION} --draft --prerelease after merging."
echo "Attach the matching Veil Core source archive and SHA256SUMS-macos.txt separately before publishing."
