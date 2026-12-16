#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib.sh
source "$ROOT_DIR/scripts/lib.sh"

usage() {
  cat <<'HELP'
Usage: scripts/nix-drv-diff-pair.sh BASE_DIR HEAD_DIR SERVICE VERSION

scripts/nix-drv-diff.sh for one service version as a release would see it:
first prepare the upstream input that release evaluates, then compare. Same
output and exit codes as nix-drv-diff.sh (stdout changed|unchanged; exit 1
failed, 3 no Nix derivation). scripts/select-service-validation.sh runs this
for every service version a Nix input change might affect.

The input is derived the way .github/workflows/service-release.yml does:
  github release   SOURCE_REF is VERSION
  dockerhub        SOURCE_REF is the commit in the image's build provenance
                   (scripts/resolve-dockerhub-release.sh; needs docker and gh)
  external-source  the external release snapshot from plan-external-release.sh
                   (needs regctl, nix and network; imgproxy)
  upstream-archive no Nix derivation, so nix-drv-diff.sh answers exit 3
The upstream source is a fresh shallow checkout of SOURCE_REF in a temp
directory (SLIM_SOURCE_CHECKOUT), so concurrent runs never share one.

Environment:
  SLIM_SOURCE_BASE_URL  where upstream repositories are cloned from
                        (default https://github.com); for tests
HELP
}
[[ "${1:-}" == -h || "${1:-}" == --help ]] && { usage; exit 0; }
[[ $# -eq 4 ]] || { usage >&2; exit 2; }
for tool in git python3; do require_cmd "$tool"; done

base_dir="$1"
head_dir="$2"
service="$3"
VERSION="$4"
is_service "$service" || { printf '[slim] ERROR: unknown service: %s\n' "$service" >&2; exit 2; }

config="${SERVICE_RELEASE_CONFIG:-$ROOT_DIR/.github/service-release-sources.json}"
# '-' placeholders keep `read` from collapsing empty tab-separated fields.
IFS=$'\t' read -r repository release_source artifact_source image_repository source_ref_tag_pattern external_descriptor < <(
  python3 - "$config" "$service" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    entry = json.load(stream)["services"][sys.argv[2]]
print(
    entry["repository"],
    entry.get("release_source", "github-release"),
    entry.get("artifact_source", "source"),
    entry.get("image_repository", "-"),
    entry.get("source_ref_tag_pattern", "-"),
    entry.get("external_release_descriptor", "-"),
    sep="\t",
)
PY
)

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/slim-nix-drv-diff-pair.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

# Shallow checkout of one ref (a tag or a commit) of a GitHub repository.
checkout_source() {
  local repo="$1" ref="$2" destination="$3"
  git init -q "$destination"
  git -C "$destination" remote add origin "${SLIM_SOURCE_BASE_URL:-https://github.com}/$repo"
  git -C "$destination" fetch -q --depth 1 origin "refs/tags/$ref:refs/tags/$ref" 2>/dev/null \
    || git -C "$destination" fetch -q --depth 1 origin "$ref"
  git -C "$destination" -c advice.detachedHead=false checkout -q --detach "$ref"
}

case "$artifact_source" in
  source)
    if [[ "$release_source" == dockerhub ]]; then
      resolver_args=("$image_repository" "$VERSION" "$repository")
      [[ "$source_ref_tag_pattern" == - ]] || resolver_args+=("$source_ref_tag_pattern")
      SOURCE_REF="$("$ROOT_DIR/scripts/resolve-dockerhub-release.sh" "${resolver_args[@]}")" \
        || { printf '[slim] ERROR: could not resolve the %s %s source ref\n' "$service" "$VERSION" >&2; exit 1; }
    else
      SOURCE_REF="$VERSION"
      # A release line may name its own repository (PostgREST's fork).
      repository="$(release_repository "$service" "$VERSION")"
    fi
    export SOURCE_REF
    log "checking out $repository at $SOURCE_REF" >&2
    checkout_source "$repository" "$SOURCE_REF" "$work_dir/source" >&2 \
      || { printf '[slim] ERROR: could not check out %s at %s\n' "$repository" "$SOURCE_REF" >&2; exit 1; }
    export SLIM_SOURCE_CHECKOUT="$work_dir/source"
    ;;
  external-source)
    [[ "$external_descriptor" != - ]] || { printf '[slim] ERROR: %s has no external release descriptor\n' "$service" >&2; exit 1; }
    log "planning the $service $VERSION external release snapshot" >&2
    "$ROOT_DIR/scripts/plan-external-release.sh" "$service" "$VERSION" "$work_dir/snapshot.json" >&2 \
      || { printf '[slim] ERROR: could not plan the %s %s external release\n' "$service" "$VERSION" >&2; exit 1; }
    export UPSTREAM_ASSETS_FILE="$work_dir/snapshot.json"
    ;;
esac

status=0
"$ROOT_DIR/scripts/nix-drv-diff.sh" "$base_dir" "$head_dir" "$service" "$VERSION" || status=$?
exit "$status"
