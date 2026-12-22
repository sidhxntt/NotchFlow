#!/usr/bin/env bash
# Shared reader for the paths whose changes cut an app release: the quoted
# entries of the `paths:` list under `on.push` in auto-release-tag.yml.
# Sourced by Tests/verify_release_tag_paths.sh and
# scripts/verify-whatsnew-entry.sh so both read the list the same way.
#
#   source scripts/release-paths.sh
#   load_release_paths [WORKFLOW]   # fills RELEASE_PATH_PATTERNS
#   is_release_path FILE            # 0 when FILE would cut a release

RELEASE_PATH_PATTERNS=()

load_release_paths() {
  local workflow="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.github/workflows/auto-release-tag.yml}"
  local pattern
  RELEASE_PATH_PATTERNS=()
  [ -f "$workflow" ] || return 1
  while IFS= read -r pattern; do
    RELEASE_PATH_PATTERNS+=("$pattern")
  done < <(awk '
    /^    paths:$/ { inside = 1; next }
    inside && /^      - / { line = $0; sub(/^      - /, "", line); gsub(/\047/, "", line); print line; next }
    inside { exit }
  ' "$workflow")
  [ "${#RELEASE_PATH_PATTERNS[@]}" -gt 0 ]
}

# GitHub's `**` matches across folders; in a bash pattern `*` already does.
is_release_path() {
  local file="$1" pattern
  for pattern in ${RELEASE_PATH_PATTERNS[@]+"${RELEASE_PATH_PATTERNS[@]}"}; do
    pattern="${pattern//\*\*/*}"
    # shellcheck disable=SC2053
    [[ "$file" == $pattern ]] && return 0
  done
  return 1
}
