#!/usr/bin/env bash
# Select the {service, version} pairs pull request validation must build.
#
#   select-service-validation.sh [--needs-nix] BASE_REV HEAD_REV
#
# Run from a git checkout where both revisions exist. Prints
# {"include":[{"service":"...","version":"..."},...]} on stdout (the include
# list may be empty) and a human-readable summary on stderr. The versions come
# from the release poller's --validation-versions mode so both stay on one
# source of truth; the services come from what each changed path can affect:
#
#   1. A service's own inputs (services/<svc>/**, sources/<svc>, its registry
#      entry) select that service: every pair the poller reports.
#   2. The release plumbing every release runs identically (the two workflows,
#      scripts/plan-release-revision.sh) selects a fixed canary set at its
#      newest version only, see CANARY_SERVICES below.
#   3. Nix inputs (nix/**, flake.nix, flake.lock, and helper scripts read only
#      through a Nix expression, nix/repo-scripts.nix) select the pairs whose
#      Nix derivations actually differ: scripts/nix-drv-diff-pair.sh (override
#      with SLIM_NIX_DRV_DIFF) compares BASE_REV against this checkout per pair.
#      Pairs already selected by another rule skip the comparison.
#   4. A script that only some recipe backends run selects fully the services
#      whose recipe uses it, derived from the recipes (loaded for linux and
#      darwin) and the registry, never from service names.
#   5. Anything else, and any classification or recipe-load error, selects
#      every service fully. Selection never fails open to "nothing".
#
# --needs-nix prints "true" or "false": whether any changed path is a Nix
# input (rule 3), so a workflow can install Nix only when it will be used.
#
# Environment:
#   SLIM_NIX_DRV_DIFF       command evaluated as `CMD BASE_DIR HEAD_DIR SERVICE
#                           VERSION`; stdout changed|unchanged, exit 1 failed
#                           (selects the pair), exit 3 no derivation (drops the
#                           service). Default: scripts/nix-drv-diff-pair.sh.
#   SLIM_NIX_DRV_DIFF_JOBS  pairs compared at once (default 2; every comparison
#                           runs two Nix evaluations)
#   SERVICE_RELEASE_CONFIG  registry path (default .github/service-release-sources.json)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${SERVICE_RELEASE_CONFIG:-$ROOT_DIR/.github/service-release-sources.json}"
REGISTRY_PATH=".github/service-release-sources.json"
POLLER="$ROOT_DIR/scripts/poll-service-releases.sh"
export SLIM_NIX_DRV_DIFF="${SLIM_NIX_DRV_DIFF:-$ROOT_DIR/scripts/nix-drv-diff-pair.sh}"

mode=select
if [[ "${1:-}" == "--needs-nix" ]]; then
  mode=needs-nix
  shift
fi
if (( $# != 2 )); then
  printf 'usage: %s [--needs-nix] BASE_REV HEAD_REV\n' "$0" >&2
  exit 2
fi
BASE_REV="$1"
HEAD_REV="$2"

for command_name in git python3; do
  command -v "$command_name" >/dev/null 2>&1 || {
    printf 'required command not found: %s\n' "$command_name" >&2
    exit 1
  }
done
[[ -f "$CONFIG_FILE" ]] || {
  printf 'service release config not found: %s\n' "$CONFIG_FILE" >&2
  exit 1
}
for rev in "$BASE_REV" "$HEAD_REV"; do
  git rev-parse --verify --quiet "$rev^{commit}" >/dev/null || {
    printf 'revision not found: %s\n' "$rev" >&2
    exit 1
  }
done

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/select-service-validation.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

# The registry as it was at each revision. A registry missing at the base
# (the file is being introduced) reads as empty, so every service counts as
# changed.
printf '{}\n' > "$work_dir/base-registry.json"
if git cat-file -e "$BASE_REV:$REGISTRY_PATH" 2>/dev/null; then
  git show "$BASE_REV:$REGISTRY_PATH" > "$work_dir/base-registry.json"
fi
git show "$HEAD_REV:$REGISTRY_PATH" > "$work_dir/head-registry.json"

git diff -z --name-only --no-renames "$BASE_REV" "$HEAD_REV" > "$work_dir/changed-paths"

python3 - "$mode" "$ROOT_DIR" "$CONFIG_FILE" "$POLLER" "$BASE_REV" \
  "$work_dir/base-registry.json" "$work_dir/head-registry.json" "$work_dir/changed-paths" <<'PY'
import concurrent.futures
import json
import os
import pathlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

mode, root_dir, config_file, poller, base_rev, base_file, head_file, paths_file = sys.argv[1:]
root = pathlib.Path(root_dir)
with open(paths_file, "rb") as fh:
    paths = [p for p in fh.read().decode("utf-8", "surrogateescape").split("\0") if p]


def load(path):
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


config = load(config_file)
registry = list(config["services"])
registry_entries = config["services"]
base = load(base_file)
head = load(head_file)


def say(message=""):
    print(message, file=sys.stderr, flush=True)


REGISTRY_FILE = ".github/service-release-sources.json"

# Rule 2. A change to the release plumbing every release runs identically is
# proven on this fixed set, at each member's newest version only. Together the
# members cover every source and packaging mode the shared plan and build path
# branches on, so a break in it shows up here without building every service:
CANARY_SERVICES = (
    "postgres",   # Docker Hub source resolution, identity service, multi-line versions, orioledb
    "studio",     # Docker Hub source resolution with a source-ref tag pattern, Node/pnpm Nix build
    "imgproxy",   # external release snapshot, external-source backend, mirrored image
    "vector",     # external release snapshot, upstream-archive backend, mirrored image
    "postgrest",  # image backend on linux and Nix on darwin, release-asset resolution
    "storage",    # GitHub release source, identity service, Node/npm Nix build
)
# Every release (build and validation alike) runs these identically for every
# service: service-release.yml's plan job calls plan-release-revision.sh on both
# its external and its regular branch.
CANARY_PATHS = {
    ".github/workflows/service-release.yml",
    ".github/workflows/service-validation.yml",
    "scripts/plan-release-revision.sh",
}

# Never reached by validation: service-release.yml runs them only from jobs
# gated on publish == true, and validation plans publish=false. Repository
# checks run their host tests.
PUBLISH_ONLY_PATHS = {
    "scripts/assert-revision-unpublished.sh",
    "scripts/publish-native-oci.ts",
    "scripts/ecr-mirror.ts",
    "scripts/slim-native.ts",
}
# The selection tooling itself: its host tests run in repository checks and
# nothing it does reaches a build.
SELECTION_TOOLING_PATHS = {
    "scripts/select-service-validation.sh",
    "scripts/nix-drv-diff.sh",
    "scripts/nix-drv-diff-pair.sh",
}

# Rule 3. Inputs only Nix evaluation reads: nix/**, the flake, and the helper
# scripts nix/repo-scripts.nix snapshots into derivations. Callers checked for
# each script (grep of scripts/, nix/, services/, .github/): portable-darwin-
# fixup.sh is run from nix/ only; prune-runtime-tree.sh from nix/ and, for the
# image backend, build-artifact-from-image.sh (so it is also in BACKEND_SCRIPTS).
# scripts/lib.sh and validate-artifact-symlinks.py are also read by non-Nix
# scripts, so they stay on the fallback rule.
NIX_ONLY_PATHS = {
    "flake.nix",
    "flake.lock",
    "scripts/portable-darwin-fixup.sh",
    "scripts/prune-runtime-tree.sh",
    # prune-runtime-tree.sh copies both into every pruned rootfs, and
    # nix/repo-scripts.nix snapshots them into its derivation.
    "LICENSE",
    "THIRD_PARTY_NOTICES.md",
}


def is_nix_input(path):
    return path in NIX_ONLY_PATHS or path.startswith("nix/")


# Rule 4. Scripts only some recipe backends run, mapped to the services that
# use them. Callers verified by reading build-artifact.sh (backend dispatch),
# ci-build-service.sh, build-image-from-artifact.sh and service-release.yml.
def backend_is(name):
    return (
        f"ARTIFACT_BACKEND={name} on a target OS",
        lambda facts: any(r["backend"] == name for r in facts["recipes"].values()),
    )


NIX_BACKEND = backend_is("nix")
IMAGE_BACKEND = backend_is("image")
UPSTREAM_ARCHIVE_BACKEND = backend_is("upstream-archive")
MIRROR_IMAGE = (
    "IMAGE_RELEASE_MODE=mirror",
    lambda facts: any(r["image_mode"] == "mirror" for r in facts["recipes"].values()),
)
IDENTITY = ("identity_service (lib.sh)", lambda facts: facts["identity"])
DOCKERHUB = (
    "release_source=dockerhub",
    lambda facts: facts["entry"].get("release_source") == "dockerhub",
)
# plan-external-release.sh and its helpers run only for services released from
# an external descriptor snapshot (service-release.yml plan job, external branch).
EXTERNAL_RELEASE = (
    "external_release_descriptor",
    lambda facts: bool(facts["entry"].get("external_release_descriptor")),
)
BACKEND_SCRIPTS = {
    "scripts/build-artifact-from-nix.sh": NIX_BACKEND,
    "scripts/prepare-nix-release.sh": NIX_BACKEND,
    "scripts/build-artifact-from-image.sh": IMAGE_BACKEND,
    "scripts/prune-runtime-tree.sh": IMAGE_BACKEND,
    "LICENSE": IMAGE_BACKEND,
    "THIRD_PARTY_NOTICES.md": IMAGE_BACKEND,
    "scripts/build-artifact-from-upstream.sh": UPSTREAM_ARCHIVE_BACKEND,
    "scripts/extract-upstream-archive.py": UPSTREAM_ARCHIVE_BACKEND,
    "scripts/record-archive-digest.py": UPSTREAM_ARCHIVE_BACKEND,
    "scripts/mirror-upstream-image.sh": MIRROR_IMAGE,
    "scripts/verify-oci-mirror.py": MIRROR_IMAGE,
    "scripts/identity-lib.sh": IDENTITY,
    "scripts/introspect-upstream-identity.sh": IDENTITY,
    "scripts/resolve-dockerhub-release.sh": DOCKERHUB,
    "scripts/plan-external-release.sh": EXTERNAL_RELEASE,
    "scripts/verify-external-release.sh": EXTERNAL_RELEASE,
    "scripts/resolve-external-release.sh": EXTERNAL_RELEASE,
    "scripts/external-release.py": EXTERNAL_RELEASE,
    "scripts/upstream-release.py": EXTERNAL_RELEASE,
}

_facts = {}


def recipe_facts(service):
    """What a service's recipe and registry entry say, for linux and darwin.

    Recipes are loaded the way scripts/lib.sh's load_recipe does, once per
    target OS (a recipe may pick its backend by OS). Any failure raises, which
    the caller turns into "select every service"."""
    if service in _facts:
        return _facts[service]
    recipes = {}
    scripts = {}  # repo path a recipe variable names -> variable names
    for target_os in ("linux", "darwin"):
        script = (
            'set -euo pipefail; source "$1/scripts/lib.sh"; '
            'export TARGET_OS="$3" ARCH=arm64 VERSION=0 UPSTREAM_ASSETS_FILE=/dev/null; '
            'before="$(compgen -v)"; '
            'load_recipe "$2" >/dev/null; '
            'printf "%s\\n%s\\n" "${ARTIFACT_BACKEND:-}" "${IMAGE_RELEASE_MODE:-}"; '
            'identity_service "$2" && echo 1 || echo 0; '
            # Repo scripts a recipe names are run by builds outside Nix, so a
            # change to one must select the service. Variables that exist before
            # load_recipe (the environment, lib.sh) are not the recipe's.
            'for name in $(comm -13 <(sort <<<"$before") <(compgen -v | sort) | grep "_SCRIPT$" || true); do '
            'printf "%s\\t%s\\n" "$name" "${!name}"; done'
        )
        result = subprocess.run(
            ["bash", "-c", script, "_", root_dir, service, target_os],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )
        if result.returncode != 0:
            raise RuntimeError(
                f"could not load the {service} recipe for {target_os}: "
                + (result.stderr.strip().splitlines() or ["unknown error"])[-1]
            )
        backend, image_mode, identity, *script_lines = result.stdout.splitlines()
        recipes[target_os] = {"backend": backend, "image_mode": image_mode}
        for line in script_lines:
            name, _, value = line.partition("\t")
            if value:
                scripts.setdefault(value, []).append(name)
    _facts[service] = {
        "recipes": recipes,
        "identity": identity == "1",
        "scripts": {path: sorted(set(names)) for path, names in scripts.items()},
        "entry": registry_entries[service],
    }
    return _facts[service]


def ignored_reason(path):
    parts = pathlib.PurePosixPath(path).parts
    name = parts[-1]
    if path in CANARY_PATHS or path == REGISTRY_FILE:
        return None
    if path in NIX_ONLY_PATHS or path in BACKEND_SCRIPTS:
        return None  # inputs to a build, whatever their extension
    if path in PUBLISH_ONLY_PATHS:
        return "runs only in publish jobs, which validation never reaches; covered by repository checks"
    if path in SELECTION_TOOLING_PATHS:
        return "selection tooling covered by repository checks"
    if name.endswith(".md"):
        return "documentation"
    if path in {".gitignore", ".gitattributes"}:
        return "repository metadata"
    if parts[0] == "docs":
        return "documentation"
    if (
        len(parts) == 2
        and parts[0] == "scripts"
        and ((name.startswith("test-") and name.endswith(".sh")) or name.endswith(".test.ts"))
    ):
        return "host unit test run by repository checks"
    if parts[0] == ".github":
        return "workflow or metadata that does not affect service builds"
    return None


def registry_changes():
    base_services = base.get("services") or {}
    head_services = head.get("services") or {}
    others_differ = {k: v for k, v in base.items() if k != "services"} != {
        k: v for k, v in head.items() if k != "services"
    }
    if others_differ:
        return None
    return [
        service
        for service in registry
        if service not in base_services or base_services[service] != head_services.get(service)
    ]


full = {}  # service -> paths that select it fully
canary_paths = []
nix_paths = []
recipe_runs = {}  # service -> "recipe VAR runs PATH" reasons


def select_full(service, path):
    full.setdefault(service, []).append(path)


def select_all(path):
    for service in registry:
        select_full(service, path)


def classify(path):
    """Record what `path` selects and return the stderr explanation."""
    runners = {}  # service -> recipe variables that name this path
    for service in registry:
        names = recipe_facts(service)["scripts"].get(path)
        if names:
            runners[service] = names
    for service, names in runners.items():
        select_full(service, path)
        recipe_runs.setdefault(service, []).append(f"recipe {names[0]} runs {path}")
    note = "services whose recipe runs it: " + " ".join(
        f"{service} ({' '.join(names)})" for service, names in runners.items()
    )
    if runners and ignored_reason(path):
        return note  # a build runs it, so no ignore rule applies
    message = classify_unrun(path)
    return f"{note}; {message}" if runners else message


def classify_unrun(path):
    parts = pathlib.PurePosixPath(path).parts
    reason = ignored_reason(path)
    if reason:
        return f"ignored ({reason})"
    if len(parts) >= 3 and parts[0] == "services":
        if parts[1] in registry:
            select_full(parts[1], path)
            return parts[1]
        return f"ignored (services/{parts[1]} is not a registered service)"
    if len(parts) >= 2 and parts[0] == "sources":
        if parts[1] in registry:
            select_full(parts[1], path)
            return parts[1]
        select_all(path)
        return f"all services (source {parts[1]} is not a registered service)"
    if path == REGISTRY_FILE:
        changed = registry_changes()
        if changed is None:
            select_all(path)
            return "all services (registry changed outside .services)"
        for service in changed:
            select_full(service, path)
        return "services whose entry changed: " + (" ".join(changed) if changed else "none")
    if path in CANARY_PATHS:
        canary_paths.append(path)
        return "canary services at their newest version (shared release plumbing): " + " ".join(
            CANARY_SERVICES
        )
    notes = []
    if path in BACKEND_SCRIPTS:
        label, uses = BACKEND_SCRIPTS[path]
        users = [service for service in registry if uses(recipe_facts(service))]
        for service in users:
            select_full(service, path)
        notes.append(
            f"services with {label}: " + (" ".join(users) if users else "none registered")
        )
    if is_nix_input(path):
        nix_paths.append(path)
        notes.append("Nix derivation diff of every service version not already selected")
    if notes:
        return "; ".join(notes)
    select_all(path)
    return "all services (shared or unclassified path)"


for path in paths:
    try:
        message = classify(path)
    except Exception as error:  # a path we cannot classify must not select less
        select_all(path)
        message = f"all services (could not classify: {error})"
    say(f"{path} -> {message}")
if not paths:
    say("no changed paths")

if mode == "needs-nix":
    print("true" if nix_paths else "false")
    raise SystemExit(0)

canary_services = []
if canary_paths:
    canary_services = [service for service in CANARY_SERVICES if service in registry]
    skipped = [service for service in CANARY_SERVICES if service not in registry]
    if not canary_services:
        # A registry without a single canary member cannot vouch for the
        # plumbing: validate everything rather than nothing.
        say("no canary service is in the registry; selecting every service")
        for path in canary_paths:
            select_all(path)
    else:
        say("canary services: " + " ".join(canary_services))
        if skipped:
            say("canary services not in the registry: " + " ".join(skipped))

ordered_full = [service for service in registry if service in full]
say("selected services: " + (" ".join(ordered_full) if ordered_full else "none"))
if nix_paths:
    say("Nix derivation diff: yes")

# One poller call covers every service any rule needs.
needed = [
    service
    for service in registry
    if service in full or service in canary_services or nix_paths
]
pairs_by_service = {service: [] for service in needed}
if needed:
    result = subprocess.run(
        [poller, "--validation-versions", *needed],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        text=True,
    )
    if result.returncode != 0:
        raise SystemExit(result.returncode)
    for line in result.stdout.splitlines():
        if line:
            service, version = line.split("\t")
            pairs_by_service[service].append(version)

# pair -> reasons, in the order they were added
selected = {}


def add(service, version, reason):
    reasons = selected.setdefault((service, version), [])
    if reason not in reasons:
        reasons.append(reason)


def path_list(items):
    items = list(dict.fromkeys(items))
    return ", ".join(items[:4]) + (f" (+{len(items) - 4} more)" if len(items) > 4 else "")


for service in ordered_full:
    for version in pairs_by_service[service]:
        add(service, version, f"changed: {path_list(full[service])}")
        for reason in recipe_runs.get(service, []):
            add(service, version, reason)
for service in canary_services:
    versions = pairs_by_service[service]
    if versions:
        # The poller prints a service's versions in ascending order.
        add(service, versions[-1], f"canary for {path_list(canary_paths)}")

# Rule 3: evaluate the derivations of every remaining pair.
candidates = [
    (service, version)
    for service in registry
    for version in pairs_by_service.get(service, [])
    if (service, version) not in selected
] if nix_paths else []

if candidates:
    jobs = int(os.environ.get("SLIM_NIX_DRV_DIFF_JOBS", "2"))
    diff_command = shlex.split(os.environ["SLIM_NIX_DRV_DIFF"])
    nix_reason = path_list(nix_paths)
    no_derivation = set()
    temp_dir = tempfile.mkdtemp(prefix="select-service-validation-base.")
    base_dir = os.path.join(temp_dir, "base")
    try:
        checkout = subprocess.run(
            ["git", "worktree", "add", "--detach", "--quiet", base_dir, base_rev],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
        )
        if checkout.returncode != 0:
            say(f"could not check out {base_rev} to compare derivations: {checkout.stderr.strip()}")
            for service, version in candidates:
                add(service, version, f"Nix derivations not compared (base checkout failed): {nix_reason}")
            candidates = []

        def compare(pair):
            service, version = pair
            if service in no_derivation:
                return pair, "none", 3, "", 0.0
            started = time.monotonic()
            result = subprocess.run(
                [*diff_command, base_dir, root_dir, service, version],
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
            )
            if result.returncode == 3:
                no_derivation.add(service)
            outcome = result.stdout.strip()
            return pair, outcome, result.returncode, result.stderr, time.monotonic() - started

        if candidates:
            say(
                f"comparing Nix derivations of {len(candidates)} service versions "
                f"against {base_rev} ({jobs} at a time)"
            )
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(jobs, 1)) as pool:
            for pair, outcome, status, detail, seconds in pool.map(compare, candidates):
                service, version = pair
                label = f"{service}@{version}"
                for line in detail.splitlines():
                    say(f"  [{label}] {line}")
                if status == 0 and outcome == "changed":
                    say(f"{label}: Nix derivations changed ({seconds:.0f}s)")
                    add(service, version, f"Nix derivation changed: {nix_reason}")
                elif status == 0 and outcome == "unchanged":
                    say(f"{label}: Nix derivations unchanged ({seconds:.0f}s), not selected")
                elif status == 3:
                    say(f"{label}: no Nix derivation, not selected")
                else:
                    say(f"{label}: derivation comparison failed (exit {status}), selecting it")
                    add(service, version, f"Nix derivation comparison failed (exit {status}): {nix_reason}")
    finally:
        subprocess.run(
            ["git", "worktree", "remove", "--force", base_dir],
            stdin=subprocess.DEVNULL,
            capture_output=True,
        )
        shutil.rmtree(temp_dir, ignore_errors=True)
        subprocess.run(["git", "worktree", "prune"], stdin=subprocess.DEVNULL, capture_output=True)

# Registry order, then the poller's version order.
include = []
for service in registry:
    for version in pairs_by_service.get(service, []):
        if (service, version) in selected:
            include.append({"service": service, "version": version})
            say(f"{service}@{version}: " + "; ".join(selected[(service, version)]))
summary = " ".join(f"{pair['service']}@{pair['version']}" for pair in include)
say(f"selected pairs: {summary or 'none'}")
print(json.dumps({"include": include}, separators=(",", ":")))
PY
