#!/bin/sh
set -eu

usage() {
    printf 'Usage: %s [--print] VERSION BUILD_NUMBER\n' "$0" >&2
    exit 2
}

print_only=false
if [ "${1:-}" = "--print" ]; then
    print_only=true
    shift
fi
[ "$#" -eq 2 ] || usage
version=$1
build_number=$2

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
if ! notes=$(awk -v heading="### $version ($build_number)" '
    /^#/ { in_build = ($0 == heading); if (in_build) matches++ }
    in_build && /^- / { print "• " substr($0, 3); bullets++ }
    END { if (matches != 1 || !bullets) exit 1 }
' "$repo_dir/CHANGELOG.md"); then
    printf 'Expected one changelog entry with notes for %s (%s).\n' "$version" "$build_number" >&2
    exit 1
fi

if "$print_only"; then
    printf '%s\n' "$notes"
    exit 0
fi

locale=zh-Hans
builds=$(asc builds list --app dev.d0zingcat.yah --platform IOS --version "$version" \
    --build-number "$build_number" --processing-state VALID --exclude-expired --paginate --output json)
build_id=$(printf '%s\n' "$builds" | jq -er '.data | select(length == 1) | .[0].id') || {
    printf 'Expected one active, valid iOS build for %s (%s).\n' "$version" "$build_number" >&2
    exit 1
}

read_notes() {
    asc builds test-notes list --build-id "$build_id" --locale "$locale" --paginate --output json
}

localizations=$(read_notes)
if printf '%s\n' "$localizations" | jq -e --arg notes "$notes" \
    'any(.data[]; .attributes.whatsNew == $notes)' >/dev/null; then
    printf 'TestFlight notes already match %s (%s).\n' "$version" "$build_number"
    exit 0
fi

localization_id=$(printf '%s\n' "$localizations" | jq -r '.data[0].id // empty')
if [ -n "$localization_id" ]; then
    asc builds test-notes update --localization-id "$localization_id" --whats-new "$notes" --output json >/dev/null
else
    asc builds test-notes create --build-id "$build_id" --locale "$locale" --whats-new "$notes" --output json >/dev/null
fi

localizations=$(read_notes)
printf '%s\n' "$localizations" | jq -e --arg notes "$notes" \
    'any(.data[]; .attributes.whatsNew == $notes)' >/dev/null
printf 'Verified TestFlight notes for %s (%s).\n' "$version" "$build_number"
