#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: scripts/push-image.sh REF

Push a loaded image, repeating the push when the registry rejects it. GHCR
intermittently answers "unknown blob" for a layer or config it accepted
seconds earlier. Repeating the push is safe: it uploads only the blobs the
registry does not report, and the tag moves only once the manifest is accepted.
USAGE
}

[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { usage; exit 0; }
[[ $# -eq 1 ]] || { usage >&2; exit 2; }

ref="$1"
attempts=4
delay=10

for ((attempt = 1; ; attempt++)); do
  if docker push "$ref"; then
    exit 0
  fi
  if ((attempt == attempts)); then
    printf 'could not push %s after %s attempts\n' "$ref" "$attempts" >&2
    exit 1
  fi
  printf 'push of %s failed; retrying in %ss (%s/%s)\n' \
    "$ref" "$delay" "$attempt" "$attempts" >&2
  sleep "$delay"
  delay=$((delay * 2))
done
