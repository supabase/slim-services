#!/usr/bin/env bash
# Integration test for scripts/nix-drv-diff.sh. It evaluates real derivations of
# this checkout (no mocks, nothing is built) for one cheap service, Auth, from a
# synthetic upstream source. Needs a Nix with the flake inputs already fetched.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib.sh
source "$ROOT_DIR/scripts/lib.sh"
for tool in git python3 nix; do require_cmd "$tool"; done

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/nix-drv-diff-test.XXXXXX")"
trap 'rm -rf "$tmp_dir"' EXIT

# A tracked-and-untracked snapshot of this checkout, so uncommitted work is
# what gets compared. Each copy is committed to a throwaway Git repository: the
# flake's relative `path:./nix/release` input resolves only inside a Git tree,
# which is how the tool evaluation (no release override) reads the flake.
snapshot() {
  local destination="$1"
  mkdir -p "$destination"
  (cd "$ROOT_DIR" && git ls-files -z --cached --others --exclude-standard) \
    | python3 -c '
import os, shutil, sys
root, destination = sys.argv[1:]
for name in sys.stdin.buffer.read().decode().split("\0"):
    if not name or name.startswith("sources/") or not os.path.lexists(os.path.join(root, name)):
        continue
    target = os.path.join(destination, name)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    shutil.copy2(os.path.join(root, name), target, follow_symlinks=False)
' "$ROOT_DIR" "$destination"
  git -C "$destination" init -q
  git -C "$destination" add -A
  git -C "$destination" -c user.name=Snapshot -c user.email=snapshot@example.test \
    -c commit.gpgsign=false commit -qm snapshot
}

replace() {
  python3 - "$@" <<'PY'
import sys
path, old, new = sys.argv[1:]
with open(path, encoding="utf-8") as stream:
    text = stream.read()
assert old in text, f"{old!r} not in {path}"
with open(path, "w", encoding="utf-8") as stream:
    stream.write(text.replace(old, new, 1))
PY
}

# Auth builds from a Go module; its go.mod is all evaluation reads.
upstream="$tmp_dir/auth-source"
mkdir -p "$upstream"
git -C "$upstream" init -q
git -C "$upstream" config user.name Fixture
git -C "$upstream" config user.email fixture@example.test
printf 'module example.test/auth\n\ngo 1.24.0\n' >"$upstream/go.mod"
git -C "$upstream" add go.mod
git -C "$upstream" commit -qm v1.0.0
git -C "$upstream" tag v1.0.0

base="$tmp_dir/base"
snapshot "$base"

# compare NAME EXPECTED  (the variant tree is the current $tmp_dir/variant)
compare() {
  local name="$1" expected="$2" actual
  actual="$(SOURCE_REF=v1.0.0 SLIM_SOURCE_CHECKOUT="$upstream" \
    "$ROOT_DIR/scripts/nix-drv-diff.sh" "$base" "$tmp_dir/variant" auth v1.0.0 2>"$tmp_dir/$name.log")" \
    || { cat "$tmp_dir/$name.log" >&2; fail "$name: nix-drv-diff.sh failed"; }
  if [[ "$actual" != "$expected" ]]; then
    grep -E ': (changed|unchanged) ' "$tmp_dir/$name.log" >&2 || true
    fail "$name: expected $expected, got $actual"
  fi
  log "ok: $name => $actual"
}
variant() {
  rm -rf "$tmp_dir/variant"
  snapshot "$tmp_dir/variant"
}

# Files no derivation reads must not matter, including repository files that
# build helpers copy from (scripts/, other services' scripts).
variant
printf '\nUnrelated edit.\n' >>"$tmp_dir/variant/README.md"
printf '\n# unrelated\n' >>"$tmp_dir/variant/scripts/smoke.sh"
printf '\n# unrelated\n' >>"$tmp_dir/variant/services/pooler/smoke.sh"
compare readme-and-unrelated-scripts unchanged

# A comment changes the file but not the derivation it evaluates to.
variant
printf '\n# comment only\n' >>"$tmp_dir/variant/nix/packages/auth.nix"
compare comment-only-nix-edit unchanged

# Another service's Nix expression leaves Auth alone.
variant
replace "$tmp_dir/variant/nix/packages/pgmeta.nix" "runHook preInstall" "runHook preInstall; echo other-service-change"
compare other-service-nix unchanged

# A semantic change to Auth's own Nix expression.
variant
replace "$tmp_dir/variant/nix/packages/auth.nix" 'env.CGO_ENABLED = "0";' 'env.CGO_ENABLED = "1";'
compare own-nix changed
grep -q 'runtime x86_64-linux: changed' "$tmp_dir/own-nix.log" || fail "own-nix: runtime change not reported per system"

# Packaging code shared by every service is caught through the dummy rootfs.
variant
replace "$tmp_dir/variant/nix/archive.nix" 'zstd --no-progress -19' 'zstd --no-progress -18'
compare shared-archive-nix changed
grep -q 'archive x86_64-linux: changed' "$tmp_dir/shared-archive-nix.log" || fail "shared-archive-nix: archive change not reported"

# The smoke harness's postgres is built from the plain flake with no release
# override (nix_tool), so a change to it must be seen although it is not part of
# any release derivation.
variant
replace "$tmp_dir/variant/nix/packages.nix" 'postgresql_16 = pkgs.postgresql_16;' 'postgresql_16 = pkgs.postgresql_16.overrideAttrs (old: { pname = old.pname + "-drv-diff-test"; });'
compare tool-postgresql changed
grep -q 'tool postgresql_16@x86_64-linux: changed' "$tmp_dir/tool-postgresql.log" || fail "tool-postgresql: tool change not reported"
grep -q 'runtime x86_64-linux: unchanged' "$tmp_dir/tool-postgresql.log" || fail "tool-postgresql: runtime should be unchanged"

log "nix-drv-diff tests passed"
