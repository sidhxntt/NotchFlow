#!/usr/bin/env bash
# One source of truth for the public URLs: NotchFlow/Resources/input.json.
# The code fallback, the README, RELEASING.md and the OpenRouter referer must
# name the same product site and privacy page, and nothing outside web/ may
# point at the notch.website domain, which serves an unrelated product.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

fail() {
  printf 'site URL check failed: %s\n' "$*" >&2
  exit 1
}

input=NotchFlow/Resources/input.json
website="$(/usr/bin/plutil -extract website raw -o - "$input")"
privacy="$(/usr/bin/plutil -extract privacyURL raw -o - "$input")"
[[ "$website" == https://* ]] || fail "input.json website is not HTTPS: $website"
[[ "$privacy" == https://* ]] || fail "input.json privacyURL is not HTTPS: $privacy"
site_origin="${website%/}"

grep -Fq "website: \"$website\"" NotchFlow/Sources/Capabilities/AboutContentConfiguration.swift \
  || fail "AboutContentConfiguration.default website differs from input.json"
grep -Fq "privacyURL: \"$privacy\"" NotchFlow/Sources/Capabilities/AboutContentConfiguration.swift \
  || fail "AboutContentConfiguration.default privacyURL differs from input.json"
grep -Fq "\"HTTP-Referer\": \"$site_origin\"" NotchFlow/Sources/AIService.swift \
  || fail "the OpenRouter referer is not the input.json website"
grep -Fq "]($website)" README.md || fail "README.md does not link the input.json website"
grep -Fq "($privacy)" README.md || fail "README.md does not link the input.json privacy page"
grep -Fq "\`$privacy\`" RELEASING.md || fail "RELEASING.md names a different privacy page"
grep -Fq "$privacy" PRIVACY.md || fail "PRIVACY.md names a different privacy page"

if grep -rnE 'https?://(www\.)?notch\.website' \
  --include='*.swift' --include='*.md' --include='*.json' --include='*.sh' --include='*.yml' \
  NotchFlow Tests scripts .github README.md RELEASING.md PRIVACY.md CONTRIBUTING.md install.sh manifests; then
  fail 'a URL still points at the notch.website domain'
fi

printf 'Site URLs agree with input.json.\n'
