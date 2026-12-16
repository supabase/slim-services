#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib.sh
source "$ROOT_DIR/scripts/lib.sh"
# shellcheck source=scripts/nix.sh
source "$ROOT_DIR/scripts/nix.sh"

usage() {
  cat <<'HELP'
Usage: scripts/nix-drv-diff.sh BASE_DIR HEAD_DIR SERVICE VERSION

Decide whether one service version's Nix derivations differ between two
checkouts of this repository, by evaluating (never building) them:

  runtime   packages.<system>.default for every system the service's recipe
            builds with Nix (all three, or aarch64-darwin only for PostgREST)
  archive   packages.<system>.archive for all three systems, from a dummy rootfs
  image     packages.<system>.image for the Linux systems (not for services
            released by mirroring the upstream image), from a dummy rootfs
  tool      packages.<system>.<attr> for every tool attribute the repository's
            scripts build with nix_tool (today the smoke harness's postgresql_16),
            for all three systems. nix_tool evaluates the plain flake, against
            the checked-in nix/release placeholder, with no release override, so
            this side of the comparison uses none either.

The archive and image derivations catch changes to nix/archive.nix,
nix/images/** and a service's overlay and runtime.env. Both checkouts evaluate
the same release input, prepared once by this checkout's scripts from the
upstream source (see scripts/prepare-nix-release.sh), so only repository
differences can change a derivation.

stdout   one word: changed or unchanged
stderr   per-attribute detail and evaluation timings
exit     0 comparison succeeded; 1 preparation or evaluation failed (treat as
         changed); 2 usage error; 3 the service has no Nix derivation

Environment:
  SOURCE_REF             upstream ref to evaluate (the recipe default applies
                         when unset); the checkout must be clean at that ref
  SLIM_SOURCE_CHECKOUT   absolute path of the upstream checkout (default: the
                         recipe's SOURCE_DIR under this checkout)
  UPSTREAM_ASSETS_FILE   external release snapshot, for services released from
                         one (imgproxy)
  UPSTREAM_ASSET_URL, UPSTREAM_ASSET_SHA256
                         PostgREST release asset; a placeholder digest is used
                         when unset because it is identical on both sides
HELP
}
[[ "${1:-}" == -h || "${1:-}" == --help ]] && { usage; exit 0; }
[[ $# -eq 4 ]] || { usage >&2; exit 2; }
for tool in git tar python3 nix; do require_cmd "$tool"; done

base_dir="$1"
head_dir="$2"
service="$3"
VERSION="$4"
for dir in "$base_dir" "$head_dir"; do
  [[ -f "$dir/flake.nix" ]] || { printf '[slim] ERROR: not a checkout of this repository: %s\n' "$dir" >&2; exit 2; }
done
base_dir="$(cd "$base_dir" && pwd -P)"
head_dir="$(cd "$head_dir" && pwd -P)"
is_service "$service" || { printf '[slim] ERROR: unknown service: %s\n' "$service" >&2; exit 2; }

# Nix systems whose runtime the recipe builds with Nix. A recipe may choose its
# backend per target OS (PostgREST is Nix only on macOS), so ask it per OS.
recipe_value() {
  local target_os="$1" variable="$2"
  (
    export TARGET_OS="$target_os" ARCH=arm64 VERSION
    export UPSTREAM_ASSETS_FILE="${UPSTREAM_ASSETS_FILE:-/dev/null}"
    load_recipe "$service" >/dev/null
    printf '%s' "${!variable:-}"
  )
}
runtime_systems=()
[[ "$(recipe_value linux ARTIFACT_BACKEND)" == nix ]] && runtime_systems+=(x86_64-linux aarch64-linux)
[[ "$(recipe_value darwin ARTIFACT_BACKEND)" == nix ]] && runtime_systems+=(aarch64-darwin)
if (( ${#runtime_systems[@]} == 0 )); then
  printf '[slim] ERROR: %s has no Nix derivation (it is released from an upstream archive or image)\n' "$service" >&2
  exit 3
fi
image_release_mode="$(recipe_value linux IMAGE_RELEASE_MODE)"

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/slim-nix-drv-diff.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

# Runtime input: the exact release.json and source/ a build would evaluate,
# minus the dependency hashes. They only pin fixed-output fetches whose
# placeholders (fakeHash) evaluate to a stable derivation.
if [[ "$service" == postgrest ]]; then
  export UPSTREAM_ASSET_URL="${UPSTREAM_ASSET_URL:-https://github.com/$(release_repository "$service" "$VERSION")/releases/download/$VERSION/postgrest-$VERSION-macos-aarch64.tar.xz}"
  export UPSTREAM_ASSET_SHA256="${UPSTREAM_ASSET_SHA256:-0000000000000000000000000000000000000000000000000000000000000000}"
fi
runtime_release="$work_dir/runtime-release"
log "preparing $service $VERSION release input" >&2
"$ROOT_DIR/scripts/prepare-nix-release.sh" "$service" "$VERSION" "$runtime_release" >&2 \
  || { printf '[slim] ERROR: could not prepare the %s %s release input\n' "$service" "$VERSION" >&2; exit 1; }

# Packaging input: a placeholder rootfs shaped like the archive/image release
# directories scripts/archive-artifact.sh and build-image-from-artifact.sh make.
packaging_release="$work_dir/packaging-release"
mkdir -p "$packaging_release/rootfs/bin"
printf '#!/bin/sh\n' >"$packaging_release/rootfs/bin/$service"
chmod 0755 "$packaging_release/rootfs/bin/$service"
# Identity services carry their upstream runtime identity into the image.
has_identity=0
identity_service "$service" && has_identity=1
python3 - "$packaging_release/release.json" "$service" "$has_identity" <<'PY'
import json, sys
path, service, has_identity = sys.argv[1:]
release = {"service": service, "archive_prefix": service, "image_tag": f"slim-drv-diff/{service}:dummy",
           "identity": {"uid": 1000, "gid": 1000, "name": service, "mode": "0700"} if has_identity == "1" else {},
           "labels": {}}
with open(path, "w", encoding="utf-8") as stream:
    json.dump(release, stream, indent=2)
    stream.write("\n")
PY

json_list() {
  local item separator=''
  printf '['
  for item in "$@"; do printf '%s"%s"' "$separator" "$item"; separator=' '; done
  printf ']'
}
all_systems=(x86_64-linux aarch64-linux aarch64-darwin)
image_systems=(x86_64-linux aarch64-linux)
[[ "$image_release_mode" == mirror ]] && image_systems=()

# One evaluation per release input and revision covers every system.
evaluate() {
  local tree="$1" release="$2" expression="$3" output="$4" started=$SECONDS
  if ! NIX_FLAKE_ROOT="$tree" nix_release eval "$release" packages --json --apply "$expression" \
    >"$output" 2>"$output.log"; then
    cat "$output.log" >&2
    printf '[slim] ERROR: evaluating %s in %s failed\n' "$(basename "$release")" "$tree" >&2
    return 1
  fi
  log "evaluated $(basename "$release") in $tree ($((SECONDS - started))s)" >&2
}

# Tool attributes: every name scripts/ passes to nix_tool. The definition and
# this script are excluded so the usage text above is not read as a call.
tool_attrs=()
while IFS= read -r attr; do
  [[ -n "$attr" ]] && tool_attrs+=("$attr")
done < <(grep -rhoE --exclude=nix-drv-diff.sh --exclude='test-*' '\bnix_tool [A-Za-z_][A-Za-z0-9_]*' "$ROOT_DIR/scripts" | awk '{print $2}' | sort -u)
tool_expression="p: { tool = builtins.listToAttrs (builtins.concatMap (s: map (a: { name = a + \"@\" + s; value = (p.\${s}.\${a}.drvPath or null); }) $(json_list "${tool_attrs[@]}")) $(json_list "${all_systems[@]}")); }"

runtime_expression="p: { runtime = builtins.listToAttrs (map (s: { name = s; value = p.\${s}.default.drvPath; }) $(json_list "${runtime_systems[@]}")); }"
packaging_expression="p: {
  archive = builtins.listToAttrs (map (s: { name = s; value = p.\${s}.archive.drvPath; }) $(json_list "${all_systems[@]}"));
  image = builtins.listToAttrs (map (s: { name = s; value = p.\${s}.image.drvPath; }) $(json_list "${image_systems[@]}"));
}"

# What nix_tool builds, evaluated the way it builds it: the plain flake of the
# tree, no --override-input, no lock file writes.
evaluate_tools() {
  local tree="$1" output="$2" started=$SECONDS
  if ! nix --extra-experimental-features 'nix-command flakes' --accept-flake-config eval \
    "$tree#packages" --no-write-lock-file --json --apply "$tool_expression" >"$output" 2>"$output.log"; then
    cat "$output.log" >&2
    printf '[slim] ERROR: evaluating the tool packages in %s failed\n' "$tree" >&2
    return 1
  fi
  log "evaluated tool packages in $tree ($((SECONDS - started))s)" >&2
}

# The two revisions evaluate independently, so run them side by side.
evaluate_side() {
  local side="$1" tree="$2"
  evaluate "$tree" "$runtime_release" "$runtime_expression" "$work_dir/$side-runtime.json" \
    && evaluate "$tree" "$packaging_release" "$packaging_expression" "$work_dir/$side-packaging.json" \
    && { (( ${#tool_attrs[@]} == 0 )) || evaluate_tools "$tree" "$work_dir/$side-tool.json"; }
}
evaluate_side base "$base_dir" & base_pid=$!
evaluate_side head "$head_dir" & head_pid=$!
failed=0
wait "$base_pid" || failed=1
wait "$head_pid" || failed=1
(( failed == 0 )) || exit 1

python3 - "$work_dir" <<'PY'
import json, os, sys
work = sys.argv[1]
def load(side):
    drvs = {}
    for part in ("runtime", "packaging", "tool"):
        if part == "tool" and not os.path.exists(f"{work}/{side}-tool.json"):
            continue
        with open(f"{work}/{side}-{part}.json", encoding="utf-8") as stream:
            for kind, systems in json.load(stream).items():
                for system, drv in systems.items():
                    drvs[(kind, system)] = drv
    return drvs
base, head = load("base"), load("head")
changed = False
for key in sorted(base.keys() | head.keys()):
    kind, system = key
    if key in base and base[key] == head.get(key):
        print(f"[slim] {kind} {system}: unchanged {base[key]}", file=sys.stderr)
    else:
        changed = True
        print(f"[slim] {kind} {system}: changed {base.get(key)} -> {head.get(key)}", file=sys.stderr)
print("changed" if changed else "unchanged")
PY
