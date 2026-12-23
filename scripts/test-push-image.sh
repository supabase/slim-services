#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REF="ghcr.io/supabase/cli/realtime:v2.196.0-r0-linux-amd64"
temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/push-image-test.XXXXXX")"
trap 'rm -rf "$temp_dir"' EXIT
mkdir -p "$temp_dir/bin"

# Fails the first FAIL_PUSHES pushes the way GHCR does: the layer is accepted,
# then the registry rejects the manifest that references it.
cat >"$temp_dir/bin/docker" <<'SH'
#!/bin/sh
set -eu
[ "$*" = "push $EXPECTED_REF" ] || { echo "unexpected docker $*" >&2; exit 2; }
echo push >>"$PUSH_LOG"
echo "cb0f06d4e6fb: Pushed"
if [ "$(wc -l <"$PUSH_LOG")" -le "$FAIL_PUSHES" ]; then
  echo "unknown blob" >&2
  exit 1
fi
SH
printf '#!/bin/sh\necho "$1" >>"$SLEEP_LOG"\n' >"$temp_dir/bin/sleep"
chmod +x "$temp_dir/bin/docker" "$temp_dir/bin/sleep"

# push FAIL_PUSHES: runs the script, leaving its status, push count and delays.
push() {
  : >"$temp_dir/pushes"
  : >"$temp_dir/sleeps"
  status=0
  PATH="$temp_dir/bin:$PATH" EXPECTED_REF="$REF" FAIL_PUSHES="$1" \
    PUSH_LOG="$temp_dir/pushes" SLEEP_LOG="$temp_dir/sleeps" \
    "$ROOT_DIR/scripts/push-image.sh" "$REF" >"$temp_dir/output" 2>&1 || status=$?
  pushes="$(wc -l <"$temp_dir/pushes" | tr -d ' ')"
  delays="$(paste -sd' ' "$temp_dir/sleeps")"
}

expect() {
  [[ "$status/$pushes/$delays" == "$2" ]] || {
    printf '%s: expected status/pushes/delays %s, got %s\n' \
      "$1" "$2" "$status/$pushes/$delays" >&2
    cat "$temp_dir/output" >&2
    exit 1
  }
}

push 0
expect 'accepted push' '0/1/'

push 2
expect 'registry loses the blob twice' '0/3/10 20'

push 99
expect 'registry never accepts the image' '1/4/10 20 40'
grep -Fq "could not push $REF after 4 attempts" "$temp_dir/output"

printf 'push-image tests passed\n'
