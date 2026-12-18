#!/usr/bin/env bash
# The remote model manifest is served from this repository's main branch
# (manifests/models.json via raw.githubusercontent.com). Every installed copy
# reads it, so a malformed edit must fail here, before it is merged.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

fail() {
  printf 'model manifest check failed: %s\n' "$*" >&2
  exit 1
}

manifest=manifests/models.json
[ -f "$manifest" ] || fail "missing $manifest"
if git check-ignore -q "$manifest"; then
  fail "$manifest is ignored, so main would not serve it"
fi

# The app fetches exactly this file from the repository the updater uses.
repository="$(/usr/bin/plutil -extract UpdateRepository raw -o - NotchFlow/Resources/Info.plist)"
grep -Fq "\"https://raw.githubusercontent.com/$repository/main/$manifest\"" NotchFlow/Sources/AIService.swift \
  || fail "RemoteModelManifest does not fetch $manifest from $repository on main"

# Provider keys must be Provider cases, or the app silently ignores them.
providers="$(awk '/^enum Provider: String/,/^    var id: String/' NotchFlow/Sources/AIService.swift \
  | sed -nE 's/^    case ([a-zA-Z]+)$/\1/p' | tr '\n' ' ')"
[ -n "$providers" ] || fail "could not read the Provider cases"

PROVIDERS="$providers" node --input-type=module - "$manifest" <<'NODE'
import { readFileSync } from 'node:fs';

const fail = (message) => { console.error(`model manifest check failed: ${message}`); process.exit(1); };
const path = process.argv[2];
let manifest;
try { manifest = JSON.parse(readFileSync(path, 'utf8')); }
catch (error) { fail(`${path} is not valid JSON: ${error.message}`); }

const known = new Set(process.env.PROVIDERS.trim().split(/\s+/));
const isStringList = (value) => Array.isArray(value) && value.every((item) => typeof item === 'string' && item.length > 0);

if (manifest.version !== 1) fail('version must be 1');
const providers = manifest.providers;
if (!providers || typeof providers !== 'object' || Array.isArray(providers)) fail('providers must be an object');
const entries = Object.entries(providers);
if (entries.length === 0) fail('providers is empty, so the app would ignore the whole manifest');
for (const [key, models] of entries) {
  if (!known.has(key)) fail(`providers.${key} is not a Provider case`);
  if (key === 'custom') fail('providers.custom must not be set: the custom endpoint is the user\'s own');
  if (!isStringList(models) || models.length === 0) fail(`providers.${key} must be a non-empty list of model ids`);
}

if (manifest.efforts !== undefined) {
  if (!manifest.efforts || typeof manifest.efforts !== 'object' || Array.isArray(manifest.efforts)) fail('efforts must be an object');
  for (const [engine, models] of Object.entries(manifest.efforts)) {
    if (!models || typeof models !== 'object' || Array.isArray(models)) fail(`efforts.${engine} must be an object`);
    for (const [model, levels] of Object.entries(models)) {
      // An empty list is meaningful: "this model takes no effort flag".
      if (!Array.isArray(levels) || !levels.every((level) => typeof level === 'string' && level.length > 0)) {
        fail(`efforts.${engine}.${model} must be a list of effort levels`);
      }
    }
  }
}
if (manifest.effortsOverride !== undefined && !isStringList(manifest.effortsOverride)) {
  fail('effortsOverride must be a list of engine names');
}
NODE

printf 'Model manifest is valid and served from %s.\n' "$repository"
