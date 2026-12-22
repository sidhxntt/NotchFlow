#!/usr/bin/env bash
#
# NotchFlow — remove the data the app leaves on this Mac.
#
# Dragging NotchFlow.app to the Trash removes the program only. This script
# lists, and with --delete removes, what the app keeps elsewhere:
#
#   ~/Library/Application Support/NotchFlow     history, images, run logs, tray copies,
#                                               diagnostics, the approval hook script
#   ~/Library/Caches/com.notchflow.app          artwork and chat caches
#   ~/Library/Preferences/com.notchflow.app     settings (via `defaults delete`)
#   Keychain, service com.notchflow.app.secure  API keys, licence, trial start
#
# It never edits ~/.claude/settings.json or ~/.codex/hooks.json. Remove the
# terminal hooks from inside the app first (Settings → Agent, or Settings →
# Global in Generic mode: "Remove terminal hooks"), while it is still
# installed; this script only warns if entries remain.
#
# ~/Library/Application Support/Notch is where older NotchFlow builds kept
# history. Another app built on the same upstream project can use that folder
# too, so it is left alone unless --include-legacy is given, and even then only
# NotchFlow's own files inside it are removed.
#
#   ./scripts/uninstall.sh                     # dry run: list what would be removed
#   ./scripts/uninstall.sh --delete            # remove it (asks before deleting)
#   ./scripts/uninstall.sh --delete --yes      # remove it without asking
#
# Deactivate your licence in Settings → About first if you want to free the
# seat for another Mac; deleting the Keychain entry does not release it.
#
set -euo pipefail

BUNDLE_ID="com.notchflow.app"
KEYCHAIN_SERVICES=("com.notchflow.app.secure" "com.notchflow.app.secure.simulation")
# Overridable so the dry run can be exercised against a scratch folder.
HOME_DIR="${NOTCHFLOW_UNINSTALL_HOME:-$HOME}"

DELETE=0
ASSUME_YES=0
INCLUDE_LEGACY=0
for arg in "$@"; do
  case "$arg" in
    --delete) DELETE=1 ;;
    --yes) ASSUME_YES=1 ;;
    --include-legacy) INCLUDE_LEGACY=1 ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) printf 'Unknown option: %s\n' "$arg" >&2; exit 2 ;;
  esac
done

bold=$'\033[1m'; yellow=$'\033[33m'; reset=$'\033[0m'
info() { printf '%s==>%s %s\n' "$bold" "$reset" "$*"; }
warn() { printf '%s!%s %s\n' "$yellow" "$reset" "$*"; }

if pgrep -x NotchFlow >/dev/null 2>&1; then
  warn "NotchFlow is running. Quit it first, or it will write some of these files again."
  [ "$DELETE" -eq 1 ] && exit 1
fi

APP_SUPPORT="$HOME_DIR/Library/Application Support/NotchFlow"
CACHES="$HOME_DIR/Library/Caches/$BUNDLE_ID"
LEGACY="$HOME_DIR/Library/Application Support/Notch"
LEGACY_ITEMS=("history.json" "HistoryImages" "AgentRunLogs")

paths=()
[ -e "$APP_SUPPORT" ] && paths+=("$APP_SUPPORT")
[ -e "$CACHES" ] && paths+=("$CACHES")
if [ "$INCLUDE_LEGACY" -eq 1 ]; then
  for item in "${LEGACY_ITEMS[@]}"; do
    [ -e "$LEGACY/$item" ] && paths+=("$LEGACY/$item")
  done
  # Unreadable-archive copies kept by the history loader.
  for copy in "$LEGACY"/history.unreadable-*.json; do
    [ -e "$copy" ] && paths+=("$copy")
  done
elif [ -e "$LEGACY/history.json" ]; then
  warn "Older history remains in $LEGACY (rerun with --include-legacy to remove NotchFlow's files there)."
fi

info "Files and folders:"
if [ "${#paths[@]}" -eq 0 ]; then
  echo "  (none found)"
else
  for p in "${paths[@]}"; do echo "  $p"; done
fi
info "Preferences: defaults delete $BUNDLE_ID"
info "Keychain: every generic password with service ${KEYCHAIN_SERVICES[*]}"

for hooks in "$HOME_DIR/.claude/settings.json" "$HOME_DIR/.codex/hooks.json"; do
  if [ -f "$hooks" ] && grep -qi 'notchflow' "$hooks"; then
    warn "$hooks still mentions NotchFlow. Remove the hooks in NotchFlow Settings → Agent, or Settings → Global in Generic mode (\"Remove terminal hooks\"), before deleting the app, or edit the file by hand."
  fi
done
warn "If NotchFlow opens at login, also remove it in System Settings → General → Login Items."

if [ "$DELETE" -ne 1 ]; then
  echo
  echo "Dry run: nothing was removed. Run with --delete to remove the items above."
  exit 0
fi

if [ "$ASSUME_YES" -ne 1 ]; then
  printf 'Remove everything listed above? This cannot be undone. [y/N] '
  read -r answer
  case "$answer" in y|Y|yes|YES) ;; *) echo "Nothing removed."; exit 0 ;; esac
fi

# Guarded: on macOS's bash 3.2, expanding an empty array under `set -u` is a
# fatal "unbound variable", which stopped --delete before it reached the
# preferences and the Keychain whenever no folders were left to remove.
if [ "${#paths[@]}" -gt 0 ]; then
  for p in "${paths[@]}"; do
    rm -rf -- "$p"
    echo "removed $p"
  done
fi
if [ "$INCLUDE_LEGACY" -eq 1 ] && [ -d "$LEGACY" ] && [ -z "$(ls -A "$LEGACY")" ]; then
  rmdir "$LEGACY" && echo "removed empty $LEGACY"
fi
if [ -n "${NOTCHFLOW_UNINSTALL_HOME:-}" ]; then
  # A scratch home is a test run: the real preferences and Keychain stay.
  echo "NOTCHFLOW_UNINSTALL_HOME is set: preferences and Keychain left untouched."
else
  defaults delete "$BUNDLE_ID" >/dev/null 2>&1 && echo "removed preferences" || true
  removed=0
  for service in "${KEYCHAIN_SERVICES[@]}"; do
    while security delete-generic-password -s "$service" >/dev/null 2>&1; do
      removed=$((removed + 1))
    done
  done
  echo "removed $removed Keychain item(s)"
fi
info "Done. Move NotchFlow.app to the Trash if you have not already."
