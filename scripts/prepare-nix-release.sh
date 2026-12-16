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
and UPSTREAM_ASSET_SHA256 are both set. It downloads the asset, verifies the
digest, and records botanVersion when the binary links Botan (Supabase's fork).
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
  asset_repository="$(release_repository "$service" "$VERSION")"
  python3 - "$release_dir/release.json" "${UPSTREAM_ASSET_URL:-}" "${UPSTREAM_ASSET_SHA256:-}" "$asset_repository" <<'PYASSET'
import base64, hashlib, io, json, posixpath, re, struct, sys, tarfile, urllib.request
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

# The release binary may link Botan from Homebrew (Supabase's fork does). Botan
# encodes its minor version in the dylib name because its ABI is not stable
# across minors, so the exact Botan release must be rebuilt and bundled. Read it
# from the load commands of this exact version's binary rather than assuming it.
# This runs on Linux too, so parse the Mach-O directly instead of using otool.
MH_MAGIC_64 = 0xFEEDFACF
LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB = 0xC, 0x80000018, 0x8000001F
DYLIB_COMMANDS = {LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB}
BOTAN_DYLIB = re.compile(r"libbotan-3\.(\d+)\.dylib")

def botan_version(binary):
    if len(binary) < 32:
        raise SystemExit("postgrest binary is too small to be a Mach-O file")
    magic = struct.unpack_from("<I", binary, 0)[0]
    if magic != MH_MAGIC_64:
        raise SystemExit(f"postgrest binary must be a thin 64-bit little-endian Mach-O (magic 0x{magic:08x})")
    ncmds, sizeofcmds = struct.unpack_from("<II", binary, 16)
    end = 32 + sizeofcmds
    if end > len(binary):
        raise SystemExit("postgrest Mach-O load commands are truncated")
    found = []
    offset = 32
    for _ in range(ncmds):
        if offset + 8 > end:
            raise SystemExit("postgrest Mach-O load commands are malformed")
        cmd, size = struct.unpack_from("<II", binary, offset)
        if size < 8 or offset + size > end:
            raise SystemExit("postgrest Mach-O load command has an invalid size")
        if cmd in DYLIB_COMMANDS:
            if size < 24:
                raise SystemExit("postgrest Mach-O dylib command is too small")
            name_offset, _, current, _ = struct.unpack_from("<IIII", binary, offset + 8)
            if not 24 <= name_offset < size:
                raise SystemExit("postgrest Mach-O dylib name is out of range")
            dylib = binary[offset + name_offset:offset + size].split(b"\0", 1)[0].decode("utf-8", "replace")
            base = posixpath.basename(dylib)
            if "botan" in base.lower():
                match = BOTAN_DYLIB.fullmatch(base)
                if match is None:
                    raise SystemExit(f"unrecognized Botan dylib reference {dylib}")
                found.append((dylib, int(match.group(1)), current))
        offset += size
    if not found:
        return None
    if len(found) > 1:
        raise SystemExit("postgrest links more than one Botan dylib: " + ", ".join(f[0] for f in found))
    dylib, minor, current = found[0]
    major_field, minor_field, patch = current >> 16, (current >> 8) & 0xFF, current & 0xFF
    if major_field != 3000 + minor or minor_field != minor:
        raise SystemExit(f"{dylib} current version {major_field}.{minor_field}.{patch} does not match Botan 3.{minor}")
    return f"3.{minor}.{patch}"

with urllib.request.urlopen(url) as response:
    archive = response.read()
if hashlib.sha256(archive).hexdigest() != digest:
    raise SystemExit("PostgREST release asset does not match its SHA-256")
with tarfile.open(fileobj=io.BytesIO(archive), mode="r:xz") as tar:
    members = [m for m in tar.getmembers() if m.isfile() and posixpath.normpath(m.name) == "postgrest"]
    if len(members) != 1:
        raise SystemExit(f"expected one postgrest binary in {name}")
    binary = tar.extractfile(members[0]).read()
botan = botan_version(binary)

data.update(assetUrl=url, assetHash="sha256-" + base64.b64encode(bytes.fromhex(digest)).decode("ascii"))
if botan is not None:
    data["botanVersion"] = botan
with open(path, "w", encoding="utf-8") as stream:
    json.dump(data, stream, indent=2)
    stream.write("\n")
PYASSET
fi
