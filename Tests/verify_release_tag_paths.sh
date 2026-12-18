#!/usr/bin/env bash
# Which pushes to main cut an app release. auto-release-tag.yml lists the
# release paths; a change set touching none of them (docs, tests, the website,
# the model manifest, tooling) must not ship a signed release to every user.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
workflow="$root/.github/workflows/auto-release-tag.yml"

fail() {
  printf 'release tag path check failed: %s\n' "$*" >&2
  exit 1
}

grep -q 'paths-ignore:' "$workflow" && fail 'use an allow-list (paths:), not paths-ignore'

# The quoted entries of the `paths:` list under `on.push`.
patterns=()
while IFS= read -r pattern; do
  patterns+=("$pattern")
done < <(awk '
  /^    paths:$/ { inside = 1; next }
  inside && /^      - / { line = $0; sub(/^      - /, "", line); gsub(/\047/, "", line); print line; next }
  inside { exit }
' "$workflow")
[ "${#patterns[@]}" -gt 0 ] || fail 'no paths: list under on.push'

# GitHub's `**` matches across folders; in a bash pattern `*` already does.
releases() {
  local file="$1" pattern
  for pattern in "${patterns[@]}"; do
    pattern="${pattern//\*\*/*}"
    # shellcheck disable=SC2053
    [[ "$file" == $pattern ]] && return 0
  done
  return 1
}

for file in \
  NotchFlow/Sources/UpdaterService.swift \
  NotchFlow/Resources/Info.plist \
  NotchFlow/Resources/input.json \
  NotchFlow.xcodeproj/project.pbxproj \
  .github/workflows/release.yml \
  scripts/codesign-app.sh \
  scripts/create-dmg.sh \
  scripts/create-zip.sh; do
  releases "$file" || fail "$file changes the app but would not release"
done

for file in \
  README.md \
  RELEASING.md \
  CHANGELOG.md \
  PRIVACY.md \
  docs/edge-cases.md \
  web/src/App.jsx \
  manifests/models.json \
  Tests/verify_release_tag_paths.sh \
  Tests/NotchCapabilityTests/LicenseServiceTests.swift \
  Package.swift \
  install.sh \
  Makefile \
  scripts/next-release-version.sh \
  .github/workflows/pages.yml \
  .github/workflows/validate-pull-request.yml \
  .github/workflows/auto-release-tag.yml; do
  if releases "$file"; then
    fail "$file does not change the app but would cut a release"
  fi
done

printf 'Release tag paths cover the app and nothing else.\n'
