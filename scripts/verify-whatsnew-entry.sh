#!/usr/bin/env bash
# Every pull request that will cut an app release must bring that release's
# user-facing notes: an entry in WhatsNewService.swift for the exact version
# main will tag once the pull request is squash-merged.
#
#   scripts/verify-whatsnew-entry.sh BASE_SHA HEAD_SHA "<pull request title>"
#
# A pull request that changes none of auto-release-tag.yml's release paths
# ships no release, so it needs no entry. Otherwise the version is computed the
# way auto-release-tag.yml will compute it after the merge: the commits since
# the latest tag on BASE_SHA, plus the PR title, which becomes the squash
# commit's subject. Without a title the branch's own commits are used.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
whatsnew=NotchFlow/Sources/WhatsNewService.swift

fail() {
  printf "What's New check failed: %s\n" "$*" >&2
  exit 1
}

[ "$#" -ge 2 ] || fail 'usage: verify-whatsnew-entry.sh BASE_SHA HEAD_SHA [PR_TITLE]'
base="$1"
head="$2"
title="${3:-}"

git rev-parse --verify -q "${base}^{commit}" >/dev/null || fail "$base is not a commit"
git rev-parse --verify -q "${head}^{commit}" >/dev/null || fail "$head is not a commit"

# shellcheck source=release-paths.sh
source "$root/scripts/release-paths.sh"
load_release_paths "$root/.github/workflows/auto-release-tag.yml" \
  || fail 'no paths: list under on.push in auto-release-tag.yml'

release_files=()
while IFS= read -r file; do
  [ -n "$file" ] || continue
  if is_release_path "$file"; then
    release_files+=("$file")
  fi
done < <(git diff --name-only "$base...$head")

if [ "${#release_files[@]}" -eq 0 ]; then
  printf "No release paths changed, so this pull request ships no release and needs no What's New entry.\n"
  exit 0
fi

if [ -n "$title" ]; then
  version="$(bash "$root/scripts/next-release-version.sh" --extra-message "$title" "$base")" \
    || fail "could not compute the next release version from $base"
else
  version="$(bash "$root/scripts/next-release-version.sh" "$head")" \
    || fail "could not compute the next release version from $head"
fi

# Read the file as the pull request has it, whatever is checked out.
notes="$(git show "$head:$whatsnew" 2>/dev/null)" || fail "$whatsnew is missing at $head"

if grep -Eq "^[[:space:]]*version: \"${version//./\\.}\"" <<< "$notes"; then
  printf "What's New has an entry for %s, the version this pull request will release.\n" "$version"
  exit 0
fi

{
  printf "What's New check failed: this pull request changes the app (%s" "${release_files[0]}"
  [ "${#release_files[@]}" -gt 1 ] && printf ' and %d more file(s)' "$((${#release_files[@]} - 1))"
  printf '), so merging it releases %s,\n' "$version"
  printf 'but %s has no entry for that version.\n\n' "$whatsnew"
  printf 'Add one to the `bundled` list, written for the person using the app:\n\n'
  printf '    Entry(\n'
  printf '        version: "%s",\n' "$version"
  printf '        date: "%s",\n' "$(date -u +%Y-%m-%d)"
  printf '        features: ["…"],\n'
  printf '        improvements: ["…"],\n'
  printf '        fixes: ["…"]\n'
  printf '    ),\n\n'
  printf 'Then run `node scripts/gen-releases.mjs` and commit CHANGELOG.md with it.\n'
  printf 'The version comes from the pull request title (it becomes the squash commit) plus\n'
  printf 'the commits on main since the last tag: feat is a minor bump, fix and others a\n'
  printf 'patch, type! or BREAKING CHANGE a major one. See RELEASING.md.\n'
} >&2
exit 1
