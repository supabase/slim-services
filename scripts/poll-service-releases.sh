#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_FILE="${SERVICE_RELEASE_CONFIG:-$ROOT_DIR/.github/service-release-sources.json}"
TARGET_REPOSITORY="${GITHUB_REPOSITORY:-supabase/slim-services}"
TARGET_REF="${SERVICE_RELEASE_REF:-${GITHUB_REF_NAME:-main}}"
TARGET_WORKFLOW="${SERVICE_RELEASE_WORKFLOW:-service-release.yml}"
POLL_SERVICE="${POLL_SERVICE:-}"
POLL_DRY_RUN="${POLL_DRY_RUN:-0}"
POLL_RETRY_COOLDOWN_SECONDS="${POLL_RETRY_COOLDOWN_SECONDS:-21600}"
POLL_SUCCESS_GRACE_SECONDS="${POLL_SUCCESS_GRACE_SECONDS:-600}"
POLL_MAX_DISPATCHES_PER_SERVICE="${POLL_MAX_DISPATCHES_PER_SERVICE:-3}"
POLL_MAX_ACTIVE_RELEASES="${POLL_MAX_ACTIVE_RELEASES:-12}"
DOCKER_HUB_API_BASE="${DOCKER_HUB_API_BASE:-https://hub.docker.com/v2}"
DOCKER_HUB_API_BASE="${DOCKER_HUB_API_BASE%/}"

for positive_integer in \
  POLL_MAX_DISPATCHES_PER_SERVICE \
  POLL_MAX_ACTIVE_RELEASES; do
  value="${!positive_integer}"
  if [[ ! "$value" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s must be a positive integer: %s\n' "$positive_integer" "$value" >&2
    exit 1
  fi
done

command -v gh >/dev/null 2>&1 || {
  printf 'required command not found: gh\n' >&2
  exit 1
}
command -v python3 >/dev/null 2>&1 || {
  printf 'required command not found: python3\n' >&2
  exit 1
}
[[ -f "$CONFIG_FILE" ]] || {
  printf 'service release config not found: %s\n' "$CONFIG_FILE" >&2
  exit 1
}

if [[ "${1:-}" == "--validate-config" ]]; then
  python3 - "$CONFIG_FILE" "$ROOT_DIR" <<'PY'
import json
import pathlib
import re
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
root = pathlib.Path(sys.argv[2]).resolve()

services = data.get("services")
if not isinstance(services, dict) or not services:
    raise SystemExit("config must contain a non-empty services object")

for service, config in services.items():
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", service):
        raise SystemExit(f"invalid service name: {service}")
    repository = config.get("repository", "")
    if not re.fullmatch(r"[^/]+/[^/]+", repository):
        raise SystemExit(f"invalid repository for {service}: {repository}")
    tag_pattern = config.get("tag_pattern", "")
    re.compile(tag_pattern)
    if not tag_pattern.startswith("^") or not tag_pattern.endswith("$"):
        raise SystemExit(f"tag pattern must be anchored for {service}: {tag_pattern}")
    if not isinstance(config.get("poll"), bool):
        raise SystemExit(f"poll must be a boolean for {service}")
    release_floor = config.get("release_floor")
    release_source = config.get("release_source", "github")
    release_lines = config.get("release_lines")
    if release_source == "github-compose":
        pin = config.get("compose_pin")
        if not isinstance(pin, dict):
            raise SystemExit(f"github-compose release source requires compose_pin for {service}")
        for field in ("repository", "ref", "path", "service", "image_repository"):
            if not isinstance(pin.get(field), str) or not pin[field]:
                raise SystemExit(f"compose_pin.{field} must be a non-empty string for {service}")
        if not re.fullmatch(r"[^/]+/[^/]+", pin["repository"]):
            raise SystemExit(f"invalid compose_pin.repository for {service}: {pin['repository']}")
        if not re.fullmatch(r"[^/]+/[^/]+", pin["image_repository"]):
            raise SystemExit(f"invalid compose_pin.image_repository for {service}: {pin['image_repository']}")
        if config.get("poll") is not True:
            raise SystemExit(f"github-compose service must set poll=true for {service}")
    elif config.get("compose_pin") is not None:
        raise SystemExit(f"compose_pin requires github-compose release source for {service}")
    if (
        config.get("poll") is True
        and not config.get("external_release_descriptor")
        and release_source != "github-compose"
        and release_lines is None
    ):
        if not isinstance(release_floor, str) or not re.fullmatch(tag_pattern, release_floor):
            raise SystemExit(
                f"release_floor must match tag_pattern for polled service {service}: "
                f"{release_floor}"
            )
    if release_lines is not None:
        if release_source not in {"github", "dockerhub"}:
            raise SystemExit(
                f"release_lines requires GitHub or Docker Hub releases for {service}"
            )
        if not isinstance(release_lines, list) or not release_lines:
            raise SystemExit(f"release_lines must be a non-empty list for {service}")
        for index, line in enumerate(release_lines):
            if not isinstance(line, dict):
                raise SystemExit(f"release_lines[{index}] must be an object for {service}")
            line_pattern = line.get("tag_pattern", "")
            if not isinstance(line_pattern, str):
                raise SystemExit(f"release_lines[{index}].tag_pattern must be a string for {service}")
            try:
                re.compile(line_pattern)
            except re.error as error:
                raise SystemExit(
                    f"invalid release_lines[{index}].tag_pattern for {service}: {error}"
                ) from error
            if not line_pattern.startswith("^") or not line_pattern.endswith("$"):
                raise SystemExit(
                    f"release_lines[{index}].tag_pattern must be anchored for {service}: {line_pattern}"
                )
            line_floor = line.get("release_floor")
            if not isinstance(line_floor, str) or not re.fullmatch(line_pattern, line_floor):
                raise SystemExit(
                    f"release_lines[{index}].release_floor must match its tag_pattern for {service}: {line_floor}"
                )
            if not re.fullmatch(tag_pattern, line_floor):
                raise SystemExit(
                    f"release_lines[{index}].release_floor must match the service tag_pattern for {service}: {line_floor}"
                )
            if "repository" in line:
                if release_source != "github":
                    raise SystemExit(
                        f"release_lines[{index}].repository requires GitHub releases for {service}"
                    )
                if not isinstance(line["repository"], str) or not re.fullmatch(
                    r"[^/]+/[^/]+", line["repository"]
                ):
                    raise SystemExit(
                        f"invalid release_lines[{index}].repository for {service}: {line['repository']}"
                    )
    if release_source not in {"github", "dockerhub", "github-compose"}:
        raise SystemExit(f"unsupported release source for {service}: {release_source}")
    artifact_source = config.get("artifact_source", "source")
    if artifact_source not in {"source", "upstream-archive", "external-source"}:
        raise SystemExit(f"unsupported artifact source for {service}: {artifact_source}")
    image_release = config.get("image_release", "derived")
    if image_release not in {"derived", "mirror"}:
        raise SystemExit(f"unsupported image release mode for {service}: {image_release}")
    image_repository = config.get("image_repository", "")
    if release_source == "dockerhub" or image_release == "mirror":
        if not re.fullmatch(r"[^/]+/[^/]+", image_repository):
            message = (
                "invalid Docker Hub image repository"
                if release_source == "dockerhub"
                else "invalid mirror image repository"
            )
            raise SystemExit(
                f"{message} for {service}: {image_repository}"
            )
    source_ref_tag_pattern = config.get("source_ref_tag_pattern")
    if source_ref_tag_pattern is not None:
        if release_source != "dockerhub":
            raise SystemExit(
                f"source_ref_tag_pattern requires Docker Hub releases for {service}"
            )
        if not isinstance(source_ref_tag_pattern, str):
            raise SystemExit(
                f"source_ref_tag_pattern must be a string for {service}"
            )
        try:
            source_ref_pattern = re.compile(source_ref_tag_pattern)
        except re.error as error:
            raise SystemExit(
                f"invalid source_ref_tag_pattern for {service}: {error}"
            ) from error
        if source_ref_pattern.groups != 1:
            raise SystemExit(
                f"source_ref_tag_pattern must contain exactly one capture group for {service}"
            )
    descriptor = config.get("external_release_descriptor")
    if descriptor is not None:
        if not isinstance(descriptor, str) or not descriptor:
            raise SystemExit(f"external_release_descriptor must be a non-empty path for {service}")
        if config.get("poll") is True and release_source != "github-compose":
            raise SystemExit(f"external descriptor service must set poll=false for {service}")
        descriptor_path = root / descriptor
        if not descriptor_path.is_file() or descriptor_path.is_symlink():
            raise SystemExit(f"external descriptor not found for {service}: {descriptor_path}")

print(f"validated {len(services)} service release sources")
PY
  exit 0
fi

# --validation-versions SERVICE...: print the SERVICE<TAB>VERSION pairs pull
# request validation must build, one per line. Read-only: it never dispatches
# and never queries workflow runs, and any service it cannot resolve fails the
# command instead of being skipped.
VALIDATION_MODE=0
VALIDATION_SERVICES=""
if [[ "${1:-}" == "--validation-versions" ]]; then
  shift
  if (( $# == 0 )); then
    printf '%s\n' '--validation-versions requires at least one service' >&2
    exit 1
  fi
  VALIDATION_MODE=1
  VALIDATION_SERVICES="$*"
fi

[[ -n "${GH_TOKEN:-}" ]] || {
  printf 'GH_TOKEN is required to query releases and dispatch workflows\n' >&2
  exit 1
}

poll_configs="$(python3 - "$CONFIG_FILE" "$POLL_SERVICE" "$VALIDATION_SERVICES" <<'PY'
import json
import sys

config_file, selected_service, validation_services = sys.argv[1:]
with open(config_file, encoding="utf-8") as fh:
    services = json.load(fh)["services"]

def polled(config):
    return config.get("poll") is True and (
        not config.get("external_release_descriptor")
        or config.get("release_source") == "github-compose"
    )

if validation_services:
    # Validation mode: only the named services, in argument order. A service
    # that is not polled is marked "nonpolled" so the caller resolves it from
    # its published releases instead of an upstream feed.
    requested = list(dict.fromkeys(validation_services.split()))
    for service in requested:
        if service not in services:
            raise SystemExit(f"unknown service: {service}")
    selection = [(service, services[service]) for service in requested]
else:
    selection = list(services.items())

for service, config in selection:
    if not validation_services and selected_service and service != selected_service:
        continue
    if validation_services and not polled(config):
        print(
            service,
            config.get("repository", "-"),
            config["tag_pattern"],
            "-",
            "nonpolled",
            "-",
            "[]",
            "{}",
            sep="\t",
        )
        continue
    if polled(config):
        print(
            service,
            config["repository"],
            config["tag_pattern"],
            config.get("release_floor", "-"),
            config.get("release_source", "github"),
            config.get("image_repository", "-"),
            json.dumps(config.get("release_lines", []), separators=(",", ":")),
            json.dumps(config.get("compose_pin", {}), separators=(",", ":")),
            sep="\t",
        )
PY
)"
[[ -n "$poll_configs" ]] || exit 0

release_candidate_state() {
  local version="$1"
  RUNS_JSON="$runs_json" PUBLISHED_RELEASE_TAGS="$published_release_tags" python3 - \
    "$service" \
    "$version" \
    "$POLL_RETRY_COOLDOWN_SECONDS" \
    "$POLL_SUCCESS_GRACE_SECONDS" <<'PY'
import datetime
import json
import os
import re
import sys

svc, upstream_version, cooldown_raw, success_grace_raw = sys.argv[1:]
published = re.compile(rf"^{re.escape(svc)}-{re.escape(upstream_version)}-r(0|[1-9][0-9]*)$")
if any(published.match(tag) for tag in os.environ["PUBLISHED_RELEASE_TAGS"].splitlines()):
    print("published")
    raise SystemExit(0)
expected_title = f"Release {svc} {upstream_version}"
runs_raw = os.environ["RUNS_JSON"]
cooldown = int(cooldown_raw)
success_grace = int(success_grace_raw)
active_statuses = {"in_progress", "pending", "queued", "requested", "waiting"}
runs = json.loads(runs_raw)
matching = [run for run in runs if run.get("displayTitle") == expected_title]
if any(run.get("status") in active_statuses for run in matching):
    print("active")
    raise SystemExit(0)

def timestamp(run):
    raw = run.get("updatedAt") or run.get("createdAt")
    return datetime.datetime.fromisoformat(raw.replace("Z", "+00:00"))

completed = [
    run
    for run in matching
    if run.get("status") == "completed" and (run.get("updatedAt") or run.get("createdAt"))
]
if completed:
    latest = max(completed, key=timestamp)
    completed_at = timestamp(latest)
    now = datetime.datetime.now(datetime.timezone.utc)
    age = (now - completed_at).total_seconds()
    if latest.get("conclusion") == "success" and age < success_grace:
        print("settling")
        raise SystemExit(0)
    if latest.get("conclusion") != "success" and age < cooldown:
        print("cooling")
        raise SystemExit(0)

print("eligible")
PY
}

# Services that build against their upstream image (identity services, image
# artifact backends: upstream_image_required in scripts/lib.sh) cannot build a
# tag whose image is not published yet, even though its source release exists.
# Resolve the image reference and its index digest exactly as the build does
# (the recipe's UPSTREAM_IMAGE for the version, then resolve_image_index_digest),
# and print "present", "missing", or "unknown" (a registry error that is not a
# definitive not-found) followed by the image and any error text. These
# services release from a source tag, so the version is also the SOURCE_REF
# that recipes such as postgrest derive their image tag from.
upstream_image_state() {
  local svc="$1"
  local version="$2"
  local image error
  if ! image="$(
    VERSION="$version" SOURCE_REF="$version" bash -c \
      'source "$1/scripts/lib.sh" && load_recipe "$2" && printf "%s" "${UPSTREAM_IMAGE%%@*}"' \
      _ "$ROOT_DIR" "$svc" 2>&1
  )"; then
    printf 'unknown\t-\t%s\n' "$image"
    return 0
  fi
  if error="$(
    bash -c 'source "$1/scripts/lib.sh" && resolve_image_index_digest "$2"' \
      _ "$ROOT_DIR" "$image" 2>&1 >/dev/null
  )"; then
    printf 'present\t%s\t\n' "$image"
  elif [[ "$error" == *": not found"* ]]; then
    printf 'missing\t%s\t\n' "$image"
  else
    printf 'unknown\t%s\t%s\n' "$image" "${error//$'\n'/ }"
  fi
}

requires_upstream_image() {
  bash -c 'source "$1/scripts/lib.sh" && upstream_image_required "$2"' _ "$ROOT_DIR" "$1"
}

published_release_tags="$(
  gh api --paginate "repos/$TARGET_REPOSITORY/releases?per_page=100" \
    --jq '.[] | select(.draft | not) | .tag_name'
)"
if [[ "$VALIDATION_MODE" == 1 ]]; then
  # Validation only needs to know what is published, not what is running.
  runs_json="[]"
  active_release_count=0
else
  runs_json="$(
    gh run list \
      --repo "$TARGET_REPOSITORY" \
      --workflow "$TARGET_WORKFLOW" \
      --limit 100 \
      --json displayTitle,status,conclusion,createdAt,updatedAt
  )"
  active_release_count="$(RUNS_JSON="$runs_json" python3 - <<'PY'
import json
import os

active_statuses = {"in_progress", "pending", "queued", "requested", "waiting"}
print(
    sum(
        run.get("status") in active_statuses
        for run in json.loads(os.environ["RUNS_JSON"])
    )
)
PY
  )"
fi

# A service that cannot be resolved must fail validation selection rather than
# be skipped like a normal poll, or the service would go unvalidated.
abort_if_validating() {
  if [[ "$VALIDATION_MODE" == 1 ]]; then
    printf 'cannot select validation versions for %s\n' "$1" >&2
    exit 1
  fi
}

# Validation set for the current service (from $versions, ascending): per
# release group, the floor plus the newest unpublished version that can build
# (the newest overall when nothing is unpublished). Services that need their
# upstream image fall back to the next older tag while the image is missing.
# When no unpublished tag can build yet, the newest published version stands
# in (its image existed when it shipped); a tag that cannot build would only
# fail the check.
select_validation_versions() {
  local groups group candidate image_state image_ref image_error floor newest picks
  local needs_image=0 index newest_published
  local -a group_versions
  if requires_upstream_image "$service"; then
    needs_image=1
  fi
  groups="$(
    VERSIONS="$versions" python3 - "$release_lines_json" <<'PY'
import json
import os
import re
import sys

release_lines = json.loads(sys.argv[1])
versions = os.environ["VERSIONS"].split()
if not release_lines:
    print(*versions)
    raise SystemExit(0)
patterns = [re.compile(line["tag_pattern"]) for line in release_lines]
buckets = [[] for _ in patterns]
for version in versions:
    matched = [index for index, pattern in enumerate(patterns) if pattern.fullmatch(version)]
    if not matched:
        raise SystemExit(f"version {version} matches no release line")
    buckets[matched[0]].append(version)
for bucket in buckets:
    print(*bucket)
PY
  )"
  picks=""
  while IFS= read -r group; do
    [[ -n "$group" ]] || continue
    read -r -a group_versions <<< "$group"
    floor="${group_versions[0]}"
    picks+="$floor"$'\n'
    newest=""
    newest_published=""
    for (( index = ${#group_versions[@]} - 1; index >= 0; index-- )); do
      candidate="${group_versions[index]}"
      if [[ "$(release_candidate_state "$candidate")" == "published" ]]; then
        [[ -n "$newest_published" ]] || newest_published="$candidate"
        continue
      fi
      if (( needs_image )); then
        command -v docker >/dev/null 2>&1 || {
          printf 'required command not found: docker\n' >&2
          exit 1
        }
        IFS=$'\t' read -r image_state image_ref image_error \
          <<< "$(upstream_image_state "$service" "$candidate")"
        case "$image_state" in
          present) ;;
          missing)
            printf '%s %s: upstream image %s is not published yet; trying an older version\n' \
              "$service" "$candidate" "$image_ref" >&2
            continue
            ;;
          *)
            printf 'could not check upstream image %s for %s %s (%s)\n' \
              "$image_ref" "$service" "$candidate" "$image_error" >&2
            exit 1
            ;;
        esac
      fi
      newest="$candidate"
      break
    done
    if [[ -z "$newest" ]]; then
      newest="$newest_published"
    fi
    picks+="$newest"$'\n'
  done <<< "$groups"
  PICKS="$picks" python3 - "$service" <<'PY'
import os
import re
import sys

service = sys.argv[1]

def version_key(value):
    return tuple(
        (0, int(part)) if part.isdigit() else (1, part)
        for part in re.findall(r"\d+|\D+", value)
    )

for version in sorted(set(os.environ["PICKS"].split()), key=version_key):
    print(f"{service}\t{version}")
PY
}

# Non-polled services (external release descriptors) have no upstream feed to
# poll: validate the newest version that has already been published. With
# none published, selection fails rather than leave the service unvalidated.
select_newest_published_version() {
  local newest
  newest="$(
    PUBLISHED_RELEASE_TAGS="$published_release_tags" python3 - "$service" "$tag_pattern" <<'PY'
import os
import re
import sys

service, tag_pattern = sys.argv[1:]
pattern = re.compile(tag_pattern)
published = re.compile(rf"^{re.escape(service)}-(.+)-r(0|[1-9][0-9]*)$")

def version_key(value):
    return tuple(
        (0, int(part)) if part.isdigit() else (1, part)
        for part in re.findall(r"\d+|\D+", value)
    )

versions = set()
for tag in os.environ["PUBLISHED_RELEASE_TAGS"].splitlines():
    match = published.match(tag)
    if match and pattern.fullmatch(match.group(1)):
        versions.add(match.group(1))
if versions:
    print(max(versions, key=version_key))
PY
  )"
  if [[ -z "$newest" ]]; then
    printf 'no published release of %s to validate against\n' "$service" >&2
    abort_if_validating "$service"
  fi
  printf '%s\t%s\n' "$service" "$newest"
}

while IFS=$'\t' read -r service upstream_repository tag_pattern release_floor release_source upstream_image_repository release_lines_json compose_pin_json; do
  service_dispatch_count=0
  versions=""
  if [[ "$release_source" == "nonpolled" ]]; then
    select_newest_published_version
    continue
  fi
  if [[ "$release_source" == "github-compose" ]]; then
    command -v ruby >/dev/null 2>&1 || {
      printf 'required command not found: ruby\n' >&2
      exit 1
    }
    compose_endpoint="$(
      COMPOSE_PIN="$compose_pin_json" python3 - <<'PY'
import json
import os
import urllib.parse

pin = json.loads(os.environ["COMPOSE_PIN"])
repository = urllib.parse.quote(pin["repository"], safe="/")
path = urllib.parse.quote(pin["path"], safe="/")
ref = urllib.parse.quote(pin["ref"], safe="")
print(f"repos/{repository}/contents/{path}?ref={ref}")
PY
    )"
    if ! versions="$(
      gh api "$compose_endpoint" \
        --jq '.content' | base64 --decode | \
        COMPOSE_PIN="$compose_pin_json" TAG_PATTERN="$tag_pattern" ruby -ryaml -rjson -e '
          pin = JSON.parse(ENV.fetch("COMPOSE_PIN"))
          data = YAML.safe_load(STDIN.read, aliases: true)
          service = data.fetch("services").fetch(pin.fetch("service"))
          image = service.fetch("image")
          prefix = "#{pin.fetch("image_repository")}:"
          abort("compose image #{image.inspect} does not match #{prefix.inspect}") unless image.start_with?(prefix)
          tag = image.delete_prefix(prefix)
          pattern = Regexp.new("\\A(?:#{ENV.fetch("TAG_PATTERN")})\\z")
          abort("compose image tag #{tag.inspect} does not match #{ENV.fetch("TAG_PATTERN")}") unless pattern.match?(tag)
          puts tag
        '
    )"; then
      printf 'could not resolve pinned Compose image for %s; continuing\n' "$service" >&2
      abort_if_validating "$service"
      continue
    fi
  elif [[ "$release_source" == "dockerhub" ]]; then
    if ! versions="$(python3 - \
      "$upstream_image_repository" \
      "$tag_pattern" \
      "$release_floor" \
      "$release_lines_json" \
      "$DOCKER_HUB_API_BASE" <<'PY'
import json
import re
import sys
import urllib.parse
import urllib.request

repository, pattern_raw, release_floor, release_lines_raw, docker_hub_api_base = sys.argv[1:]
pattern = re.compile(pattern_raw)
release_lines = json.loads(release_lines_raw) if release_lines_raw else []

def version_key(value):
    return tuple(
        (0, int(part)) if part.isdigit() else (1, part)
        for part in re.findall(r"\d+|\D+", value)
    )

url = (
    f"{docker_hub_api_base.rstrip('/')}/repositories/"
    f"{urllib.parse.quote(repository, safe='/')}/tags?page_size=100&ordering=last_updated"
)
candidates = []
for _ in range(10):
    with urllib.request.urlopen(url, timeout=30) as response:
        page = json.load(response)
    for tag in page.get("results", []):
        candidate = tag.get("name", "")
        if pattern.fullmatch(candidate):
            candidates.append(candidate)
    url = page.get("next")
    if not url:
        break
if release_lines:
    line_patterns = [
        (re.compile(line["tag_pattern"]), line["release_floor"])
        for line in release_lines
    ]
    eligible = set()
    for candidate in candidates:
        matching = [
            line_floor
            for line_pattern, line_floor in line_patterns
            if line_pattern.fullmatch(candidate)
        ]
        if len(matching) != 1:
            raise SystemExit(
                f"candidate {candidate} matched {len(matching)} release lines; expected exactly one"
            )
        if version_key(candidate) >= version_key(matching[0]):
            eligible.add(candidate)
    for line in release_lines:
        line_floor = line["release_floor"]
        if line_floor not in candidates:
            raise SystemExit(1)
else:
    if release_floor not in candidates:
        raise SystemExit(1)
    floor_key = version_key(release_floor)
    eligible = {candidate for candidate in candidates if version_key(candidate) >= floor_key}
print(*sorted(eligible, key=version_key), sep="\n")
PY
    )"; then
      printf 'could not reconcile Docker Hub tags for %s from floor %s (%s); continuing\n' \
        "$service" "$release_floor" "$upstream_image_repository" >&2
      abort_if_validating "$service"
      continue
    fi
  else
    # Each release line may name its own repository (PostgREST: upstream and
    # Supabase's fork); lines without one, and services without lines, read
    # the service repository.
    release_repositories="$(
      python3 - "$upstream_repository" "$release_lines_json" <<'PY'
import json
import sys

service_repository, release_lines_raw = sys.argv[1:]
lines = json.loads(release_lines_raw) or [{}]
print(*dict.fromkeys(line.get("repository", service_repository) for line in lines), sep="\n")
PY
    )"
    release_tags_by_repository="{}"
    while IFS= read -r line_repository; do
      if ! release_tags="$(
        gh api --paginate "repos/$line_repository/releases?per_page=100" \
          --jq '.[] | select(.draft == false and .prerelease == false) | .tag_name'
      )"; then
        printf 'could not query stable releases for %s (%s); continuing\n' \
          "$service" "$line_repository" >&2
        release_tags_by_repository=""
        break
      fi
      release_tags_by_repository="$(
        RELEASE_TAGS="$release_tags" TAGS_BY_REPOSITORY="$release_tags_by_repository" \
          python3 - "$line_repository" <<'PY'
import json
import os
import sys

repository = sys.argv[1]
tags_by_repository = json.loads(os.environ["TAGS_BY_REPOSITORY"])
tags_by_repository[repository] = [
    line.strip() for line in os.environ["RELEASE_TAGS"].splitlines() if line.strip()
]
print(json.dumps(tags_by_repository, separators=(",", ":")))
PY
      )"
    done <<< "$release_repositories"
    if [[ -z "$release_tags_by_repository" ]]; then
      abort_if_validating "$service"
      continue
    fi

    if ! versions="$(TAGS_BY_REPOSITORY="$release_tags_by_repository" python3 - \
      "$upstream_repository" \
      "$tag_pattern" \
      "$release_floor" \
      "$release_lines_json" <<'PY'
import json
import os
import re
import sys

service_repository, pattern_raw, release_floor, release_lines_raw = sys.argv[1:]
tags_by_repository = json.loads(os.environ["TAGS_BY_REPOSITORY"])
lines = json.loads(release_lines_raw) or [
    {"tag_pattern": pattern_raw, "release_floor": release_floor}
]
service_pattern = re.compile(pattern_raw)
line_patterns = [re.compile(line["tag_pattern"]) for line in lines]

def version_key(value):
    return tuple(
        (0, int(part)) if part.isdigit() else (1, part)
        for part in re.findall(r"\d+|\D+", value)
    )

eligible = set()
for line, line_pattern in zip(lines, line_patterns):
    repository = line.get("repository", service_repository)
    candidates = {
        tag
        for tag in tags_by_repository[repository]
        if service_pattern.fullmatch(tag) and line_pattern.fullmatch(tag)
    }
    if line["release_floor"] not in candidates:
        raise SystemExit(
            f"release floor {line['release_floor']} was not found in {repository}"
        )
    floor_key = version_key(line["release_floor"])
    eligible |= {candidate for candidate in candidates if version_key(candidate) >= floor_key}
for candidate in eligible:
    matching = sum(bool(pattern.fullmatch(candidate)) for pattern in line_patterns)
    if matching != 1:
        raise SystemExit(
            f"candidate {candidate} matched {matching} release lines; expected exactly one"
        )
print(*sorted(eligible, key=version_key), sep="\n")
PY
    )"; then
      printf 'could not reconcile stable releases for %s; continuing\n' "$service" >&2
      abort_if_validating "$service"
      continue
    fi
  fi

  if [[ -z "$versions" ]]; then
    printf 'no stable release tags for %s match %s from floor %s\n' \
      "$service" "$tag_pattern" "$release_floor" >&2
    abort_if_validating "$service"
    continue
  fi

  if [[ "$VALIDATION_MODE" == 1 ]]; then
    select_validation_versions
    continue
  fi

  eligible_versions=""
  while IFS= read -r version; do
    [[ -n "$version" ]] || continue
    expected_run_title="Release $service $version"
    case "$(release_candidate_state "$version")" in
      published)
        printf '%s is already published as a revision of %s\n' "$service" "$version"
        ;;
      active)
        printf '%s is already being built by %s\n' "$service" "$expected_run_title"
        ;;
      cooling)
        printf '%s is cooling down after a recent unsuccessful attempt by %s\n' \
          "$service" "$expected_run_title"
        ;;
      settling)
        printf '%s is waiting for release publication after successful run %s\n' \
          "$service" "$expected_run_title"
        ;;
      *)
        eligible_versions+="$version"$'\n'
        ;;
    esac
  done <<< "$versions"
  versions="$eligible_versions"

  # Interleave only dispatchable tags so a line's published or cooling prefix
  # does not cost it a turn under the cap.
  if [[ "$release_lines_json" != "[]" ]]; then
    versions="$(
      VERSIONS="$versions" python3 - "$release_lines_json" <<'PY'
import json
import os
import re
import sys

release_lines = json.loads(sys.argv[1])
patterns = [re.compile(line["tag_pattern"]) for line in release_lines]
buckets = [[] for _ in patterns]
for version in os.environ["VERSIONS"].split():
    matched = [index for index, pattern in enumerate(patterns) if pattern.fullmatch(version)]
    buckets[matched[0]].append(version)
ordered = []
while any(buckets):
    for bucket in buckets:
        if bucket:
            ordered.append(bucket.pop(0))
print(*ordered, sep="\n")
PY
    )"
  fi

  while IFS= read -r version; do
    [[ -n "$version" ]] || continue
    if (( active_release_count >= POLL_MAX_ACTIVE_RELEASES )); then
      printf 'global active release limit %s reached; not dispatching more releases\n' \
        "$POLL_MAX_ACTIVE_RELEASES"
      break
    fi

    # A tag without its upstream image is waiting, not failing: it costs
    # neither a dispatch slot nor an active-release slot and is picked up by
    # a later poll once the image exists.
    if requires_upstream_image "$service"; then
      command -v docker >/dev/null 2>&1 || {
        printf 'required command not found: docker\n' >&2
        exit 1
      }
      IFS=$'\t' read -r image_state image_ref image_error \
        <<< "$(upstream_image_state "$service" "$version")"
      case "$image_state" in
        present) ;;
        missing)
          printf '%s %s: waiting for upstream image %s\n' \
            "$service" "$version" "$image_ref"
          continue
          ;;
        *)
          printf '::warning::could not check upstream image %s for %s %s (%s); skipping this poll\n' \
            "$image_ref" "$service" "$version" "$image_error" >&2
          continue
          ;;
      esac
    fi

    if [[ "$POLL_DRY_RUN" == "1" ]]; then
      printf 'would dispatch %s for %s stable release %s on %s\n' \
        "$TARGET_WORKFLOW" "$service" "$version" "$TARGET_REF"
    else
      printf 'dispatching %s for %s stable release %s on %s\n' \
        "$TARGET_WORKFLOW" "$service" "$version" "$TARGET_REF"
      gh workflow run "$TARGET_WORKFLOW" \
        --repo "$TARGET_REPOSITORY" \
        --ref "$TARGET_REF" \
        -f "service=$service" \
        -f "version=$version"
    fi

    service_dispatch_count=$((service_dispatch_count + 1))
    active_release_count=$((active_release_count + 1))
    if (( service_dispatch_count >= POLL_MAX_DISPATCHES_PER_SERVICE )); then
      break
    fi
  done <<< "$versions"
done <<< "$poll_configs"
