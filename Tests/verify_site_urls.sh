#!/usr/bin/env bash
# One source of truth for the public URLs: NotchFlow/Resources/input.json.
# The code fallback, the README, RELEASING.md and the OpenRouter referer must
# name the same product site and privacy page, and nothing outside web/ may
# point at the notch.website domain, which serves an unrelated product. The
# Terms, Acceptable Use and Pricing pages About links to sit beside the privacy
# page on the same host, each built from its own web/<page>/ folder.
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
# The legal pages beside the privacy page: same host and folder, the same value
# in the code fallback, and a page under web/ that the site build publishes.
legal_root="${privacy%/privacy/}"
[[ "$legal_root" != "$privacy" ]] || fail "input.json privacyURL does not end in /privacy/: $privacy"
for pair in termsURL:terms acceptableUseURL:acceptable-use pricingURL:pricing; do
  field="${pair%%:*}"
  page="${pair#*:}"
  url="$(/usr/bin/plutil -extract "$field" raw -o - "$input")" || fail "input.json has no $field"
  [[ "$url" == "$legal_root/$page/" ]] \
    || fail "input.json $field is $url, expected $legal_root/$page/ beside the privacy page"
  grep -Fq "$field: \"$url\"" NotchFlow/Sources/Capabilities/AboutContentConfiguration.swift \
    || fail "AboutContentConfiguration.default $field differs from input.json"
  [[ -f "web/$page/index.html" ]] || fail "web/$page/index.html is missing, so $url would not be published"
done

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
