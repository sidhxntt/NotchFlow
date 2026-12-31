#!/usr/bin/env bash
# The owner unlock licenses the developer's Macs without a key. It must exist
# only in local builds (`make install-release`), never in a binary a customer
# downloads: the Release workflow, the project file and the package manifest
# may not set NOTCHFLOW_OWNER_UNLOCK, and the customer simulation must not
# either, or it would stop simulating a customer.
set -euo pipefail

cd "$(dirname "$0")/.."

flag='NOTCHFLOW_OWNER_UNLOCK'
for file in .github/workflows/*.yml NotchFlow.xcodeproj/project.pbxproj Package.swift; do
    if grep -n "$flag" "$file" >/dev/null; then
        printf '%s sets %s; customer builds must not carry the owner unlock.\n' "$file" "$flag" >&2
        exit 1
    fi
done

customer_recipe="$(awk '/^install-release-customer:/{on=1; next} /^[^[:space:]]/{on=0} on' Makefile)"
if printf '%s\n' "$customer_recipe" | grep -q "$flag"; then
    printf 'install-release-customer sets %s; the simulation must run without the owner unlock.\n' "$flag" >&2
    exit 1
fi

# Without the flag the digest list must compile to empty.
grep -q "#if $flag" NotchFlow/Sources/Capabilities/LicenseService.swift || {
    printf 'LicenseService.swift no longer gates the owner digests behind %s.\n' "$flag" >&2
    exit 1
}

echo "Owner unlock is local-only."
