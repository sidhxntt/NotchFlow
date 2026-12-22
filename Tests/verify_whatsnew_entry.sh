#!/usr/bin/env bash
# Exercises scripts/verify-whatsnew-entry.sh: a pull request that will cut a
# release must carry the What's New entry for the version main will tag after
# the squash merge, and one that ships no release needs none.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/notchflow-whatsnew-entry.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

fail() {
  printf "What's New entry check failed: %s\n" "$*" >&2
  exit 1
}

repo="$tmp_dir/repo"
mkdir -p "$repo/scripts" "$repo/.github/workflows" "$repo/NotchFlow/Sources"
cp "$repo_root/scripts/verify-whatsnew-entry.sh" \
  "$repo_root/scripts/release-paths.sh" \
  "$repo_root/scripts/next-release-version.sh" "$repo/scripts/"
cp "$repo_root/.github/workflows/auto-release-tag.yml" "$repo/.github/workflows/"
git -C "$repo" init -q -b main
git -C "$repo" config user.name "NotchFlow tests"
git -C "$repo" config user.email "tests@example.invalid"
cat > "$repo/NotchFlow/Sources/WhatsNewService.swift" <<'SWIFT'
    private static let bundled: [Entry] = [
        Entry(
            version: "1.2.3",
            features: ["An older release."]
        ),
    ]
SWIFT
printf 'readme\n' > "$repo/README.md"
git -C "$repo" add -A
git -C "$repo" commit -qm 'chore: initial release'
git -C "$repo" tag v1.2.3
base="$(git -C "$repo" rev-parse HEAD)"

check() {
  (cd "$repo" && bash scripts/verify-whatsnew-entry.sh "$@") >"$tmp_dir/out" 2>&1
}

expect_pass() {
  check "$@" || { cat "$tmp_dir/out" >&2; fail "expected a pass for: $*"; }
}

expect_fail() {
  if check "$@"; then
    cat "$tmp_dir/out" >&2
    fail "expected a failure for: $*"
  fi
  grep -Fq "$expected_hint" "$tmp_dir/out" || { cat "$tmp_dir/out" >&2; fail "missing hint: $expected_hint"; }
}

# Docs only: no release, so no entry is needed whatever the title says.
git -C "$repo" switch -q -c docs
printf 'more docs\n' >> "$repo/README.md"
git -C "$repo" commit -qam 'docs: explain the tray'
expect_pass "$base" HEAD 'feat: explain the tray'
grep -Fq 'needs no What' "$tmp_dir/out" || fail 'a docs-only change should say it needs no entry'

# An app change titled feat releases 1.3.0 and must bring that entry.
git -C "$repo" switch -q main
git -C "$repo" switch -q -c feature
printf '// timer\n' > "$repo/NotchFlow/Sources/Timer.swift"
git -C "$repo" add -A
git -C "$repo" commit -qm 'fix: wip timer'
expected_hint='version: "1.3.0"'
expect_fail "$base" HEAD 'feat: add a focus timer'

# The branch's own commits do not decide the bump; the squash title does.
expected_hint='version: "1.2.4"'
expect_fail "$base" HEAD 'fix: steady the timer'

cat > "$repo/NotchFlow/Sources/WhatsNewService.swift" <<'SWIFT'
    private static let bundled: [Entry] = [
        Entry(
            version: "1.3.0",
            features: ["A focus timer."]
        ),
        Entry(
            version: "1.2.3",
            features: ["An older release."]
        ),
    ]
SWIFT
git -C "$repo" commit -qam 'docs: add the 1.3.0 notes'
expect_pass "$base" HEAD 'feat: add a focus timer'
grep -Fq 'entry for 1.3.0' "$tmp_dir/out" || fail 'a pass should name the version it found'

# A breaking title needs a major entry, even with the 1.3.0 notes present.
expected_hint='version: "2.0.0"'
expect_fail "$base" HEAD 'feat!: replace the timer format'

# The entry is read from HEAD, not from whatever is checked out.
git -C "$repo" switch -q main
expect_pass "$base" feature 'feat: add a focus timer'

printf "What's New entry checks passed.\n"
