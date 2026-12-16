#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib.sh
source "$ROOT_DIR/scripts/lib.sh"

usage() {
  cat <<'HELP'
Usage: scripts/prepare-nix-release.sh SERVICE VERSION RELEASE_DIR

Write the release input the root flake consumes (RELEASE_DIR/release.json and,
for source-built services, RELEASE_DIR/source/) for one exact service version,
without resolving dependency hashes or building anything. Release builds and
derivation comparisons share this script so both evaluate the same inputs.

Source-built services read the upstream Git checkout named by the recipe's
SOURCE_DIR (relative to this repository), which must be clean and at SOURCE_REF.
SLIM_SOURCE_CHECKOUT overrides that location with an absolute path.
Services released from a snapshot read UPSTREAM_ASSETS_FILE instead.
PostgREST resolves its release asset from GitHub unless UPSTREAM_ASSET_URL
and UPSTREAM_ASSET_SHA256 are both set.
HELP
}
[[ "${1:-}" == -h || "${1:-}" == --help ]] && { usage; exit 0; }
[[ $# -eq 3 ]] || { usage >&2; exit 2; }
for tool in git tar python3; do require_cmd "$tool"; done

service="$1"
VERSION="$2"
release_dir="$3"
load_recipe "$service"
mkdir -p "$release_dir"

source_metadata='{}'
source_repository=''
actual_ref=''
if [[ -n "${UPSTREAM_ASSETS_FILE:-}" ]]; then
  snapshot="$UPSTREAM_ASSETS_FILE"
  [[ "$snapshot" = /* ]] || snapshot="$ROOT_DIR/$snapshot"
  source_metadata="$(python3 "$ROOT_DIR/scripts/upstream-release.py" source "$snapshot" "$VERSION")"
  source_repository="$(python3 - "$snapshot" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    print(json.load(stream)["repository"])
PY
  )"
  actual_ref="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["commit"])' "$source_metadata")"
else
  source_abs="${SLIM_SOURCE_CHECKOUT:-$ROOT_DIR/${SOURCE_DIR:?recipe must define SOURCE_DIR}}"
  [[ -e "$source_abs/.git" ]] || fail "source is not a Git checkout: $source_abs"
  expected_ref="$(resolve_source_ref "$source_abs" "${SOURCE_REF:?recipe must define SOURCE_REF}")"
  actual_ref="$(git -C "$source_abs" rev-parse HEAD)"
  [[ "$actual_ref" == "$expected_ref" ]] || fail "$source_abs is at $actual_ref, expected $SOURCE_REF ($expected_ref)"
  [[ -z "$(git -C "$source_abs" status --porcelain)" ]] || fail "$source_abs has local modifications"
  source_repository="$(git -C "$source_abs" remote get-url origin 2>/dev/null || true)"
  mkdir -p "$release_dir/source"
  git -C "$source_abs" archive HEAD | tar -C "$release_dir/source" -xf -
fi

python3 - "$release_dir/release.json" "$service" "$VERSION" "$actual_ref" "$source_repository" "$source_metadata" <<'PY'
import json, re, sys
path, service, version, commit, repository, source_raw = sys.argv[1:]
source = json.loads(source_raw)
hashes = {"vendorHash": source["vendorHash"]} if "vendorHash" in source else {}
release = {"service": service, "version": version, "sourceCommit": commit,
           "sourceRepository": repository, "source": source, "hashes": hashes}
if service == "postgres":
    if re.fullmatch(r"17\.[0-9]+\.[0-9]+\.[0-9]{3}-orioledb", version):
        release["postgresMajor"] = "orioledb-17"
    elif version.split(".", 1)[0] in {"15", "17"}:
        release["postgresMajor"] = version.split(".", 1)[0]
    else:
        raise SystemExit(f"postgres release must select major 15, 17, or orioledb-17 (got {version})")
with open(path, "w", encoding="utf-8") as stream:
    json.dump(release, stream, indent=2)
    stream.write("\n")
PY

case "$service" in
  pgmeta|storage|studio)
    node_source="$release_dir/source"
    [[ "$service" == studio ]] && node_source="$node_source/apps/studio"
    node_major="$(upstream_node_major "$node_source" "$release_dir/source")"
    manager_version=''
    framework=''
    if [[ "$service" == storage ]]; then
      manager_version="$(upstream_package_manager_version "$release_dir/source" npm)"
    elif [[ "$service" == studio ]]; then
      manager_version="$(upstream_package_manager_version "$release_dir/source" pnpm)"
      # Upstream's Dockerfile stopped declaring STUDIO_FRAMEWORK once TanStack
      # Start became its only build (supabase/supabase#53199).
      framework="$(upstream_docker_arg "$node_source" STUDIO_FRAMEWORK tanstack)"
    fi
    python3 - "$release_dir/release.json" "$node_major" "$manager_version" "$framework" <<'PYMETA'
import json, sys
path, major, manager, framework = sys.argv[1:]
with open(path, encoding="utf-8") as stream:
    data = json.load(stream)
data["nodeMajor"] = int(major)
if data["service"] == "storage":
    data["npmVersion"] = manager
elif data["service"] == "studio":
    data["pnpmVersion"] = manager
    data["studioFramework"] = framework
with open(path, "w", encoding="utf-8") as stream:
    json.dump(data, stream, indent=2)
    stream.write("\n")
PYMETA
    ;;
esac

if [[ "$service" == postgrest ]]; then
  # Upstream or Supabase's fork, per the version's release line.
  asset_repository="$(release_repository "$service" "$VERSION")"
  python3 - "$release_dir/release.json" "${UPSTREAM_ASSET_URL:-}" "${UPSTREAM_ASSET_SHA256:-}" "$asset_repository" <<'PYASSET'
import base64, json, re, sys, urllib.request
path, url, digest, repository = sys.argv[1:]
with open(path, encoding="utf-8") as stream:
    data = json.load(stream)
version = data["version"]
name = f"postgrest-{version}-macos-aarch64.tar.xz"
expected = f"https://github.com/{repository}/releases/download/{version}/{name}"
if not url or not digest:
    request = urllib.request.Request(f"https://api.github.com/repos/{repository}/releases/tags/{version}", headers={"Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(request) as response:
        assets = [a for a in json.load(response)["assets"] if a["name"] == name]
    if len(assets) != 1:
        raise SystemExit(f"expected one PostgREST release asset {name}")
    url, digest = assets[0]["browser_download_url"], assets[0].get("digest", "").removeprefix("sha256:")
if url != expected or re.fullmatch("[0-9a-f]{64}", digest) is None:
    raise SystemExit("invalid PostgREST release asset URL or SHA-256")
data.update(assetUrl=url, assetHash="sha256-" + base64.b64encode(bytes.fromhex(digest)).decode("ascii"))
with open(path, "w", encoding="utf-8") as stream:
    json.dump(data, stream, indent=2)
    stream.write("\n")
PYASSET
fi
