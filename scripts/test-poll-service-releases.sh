#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 - "$ROOT_DIR" <<'PY'
import datetime
import base64
import http.server
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest


ROOT = pathlib.Path(sys.argv.pop(1))
POLLER = ROOT / "scripts" / "poll-service-releases.sh"

if shutil.which("jq") is None:
    raise SystemExit(
        "jq is required to run these tests (the fake gh runs the real --jq "
        "filter through it); install jq and retry"
    )


def published_records(tags):
    # A raw REST releases-list page: a JSON array of {tag_name, draft}
    # records, run through the real `--jq` filter by the fake `gh` below,
    # so a regression in that filter (for example dropping the draft
    # exclusion) fails these tests instead of the fixture silently
    # papering over it.
    records = []
    for tag in tags:
        if isinstance(tag, tuple):
            name, draft = tag
        else:
            name, draft = tag, False
        records.append({"tag_name": name, "draft": draft})
    return json.dumps(records)


def draft_tag(name):
    return (name, True)


def published_jsonl_from_lines(text):
    return published_records([line for line in text.splitlines() if line])


class ReleasePollerTest(unittest.TestCase):
    def setUp(self):
        self.temporary_directory = tempfile.TemporaryDirectory(prefix="release-poller-test.")
        self.directory = pathlib.Path(self.temporary_directory.name)
        self.fake_bin = self.directory / "bin"
        self.fake_bin.mkdir()
        self.trace = self.directory / "gh-trace"
        self.api_trace = self.directory / "gh-api-trace"
        self.run_trace = self.directory / "gh-run-trace"
        self.upstream_releases = self.directory / "upstream-releases"
        self.upstream_releases.write_text(
            "v2.129.0\nv2.128.3\nv2.128.2\nv2.128.1\nv2.128.0\n",
            encoding="utf-8",
        )
        # Per-repository release fixtures: a file named <owner>__<repo> here
        # overrides the shared `upstream-releases` list for that repository.
        self.upstream_releases_dir = self.directory / "upstream-releases.d"
        self.upstream_releases_dir.mkdir()
        self.release_repos_trace = self.directory / "release-repos-trace"
        self.runs = self.directory / "runs.json"
        self.runs.write_text("[]\n", encoding="utf-8")
        self.published = self.directory / "published"
        self.published.write_text(published_jsonl_from_lines(""), encoding="utf-8")
        self.config = self.directory / "service-release-sources.json"
        self.config.write_text(
            json.dumps(
                {
                    "services": {
                        "realtime": {
                            "repository": "supabase/realtime",
                            "tag_pattern": r"^v[0-9]+\.[0-9]+\.[0-9]+$",
                            "release_floor": "v2.128.0",
                            "poll": True,
                        }
                    }
                }
            ),
            encoding="utf-8",
        )
        fake_gh = self.fake_bin / "gh"
        fake_gh.write_text(
            "#!/bin/sh\n"
            "set -eu\n"
            "case \"$1\" in\n"
            "  api)\n"
            "    case \"$*\" in\n"
            "      *contents*) printf '%s\\n' \"$*\" >> \"$FAKE_API_TRACE\"; [ \"${FAKE_COMPOSE_FAILURE:-0}\" = 1 ] && exit 1; printf '%s\\n' \"$FAKE_COMPOSE_CONTENT\" ;;\n"
            "      *supabase/slim-services/releases*)\n"
            "        jq_filter=\"\"\n"
            "        prev=\"\"\n"
            "        for arg in \"$@\"; do\n"
            "          [ \"$prev\" = \"--jq\" ] && jq_filter=\"$arg\"\n"
            "          prev=\"$arg\"\n"
            "        done\n"
            "        jq -r \"$jq_filter\" \"$FAKE_PUBLISHED_RELEASES\"\n"
            "        ;;\n"
            "      *repos/*/releases*)\n"
            "        repo=$(printf '%s\\n' \"$*\" | sed -n 's#.*repos/\\([^/ ]*\\)/\\([^/ ?]*\\)/releases.*#\\1__\\2#p')\n"
            "        printf '%s\\n' \"$repo\" >> \"$FAKE_RELEASE_REPOS_TRACE\"\n"
            "        if [ -f \"$FAKE_UPSTREAM_RELEASES_DIR/$repo\" ]; then cat \"$FAKE_UPSTREAM_RELEASES_DIR/$repo\"; else cat \"$FAKE_UPSTREAM_RELEASES\"; fi\n"
            "        ;;\n"
            "      *) cat \"$FAKE_UPSTREAM_RELEASES\" ;;\n"
            "    esac\n"
            "    ;;\n"
            "  run)\n"
            "    printf '%s\\n' \"$*\" >> \"$FAKE_RUN_TRACE\"\n"
            "    cat \"$FAKE_RUNS_JSON\"\n"
            "    ;;\n"
            "  workflow)\n"
            "    printf '%s\\n' \"$*\" >> \"$FAKE_GH_TRACE\"\n"
            "    ;;\n"
            "  *)\n"
            "    printf 'unexpected gh invocation: %s\\n' \"$*\" >&2\n"
            "    exit 2\n"
            "    ;;\n"
            "esac\n",
            encoding="utf-8",
        )
        fake_gh.chmod(0o755)
        # Fake registry: `docker buildx imagetools inspect <ref>` is what
        # resolve_image_index_digest runs. Refs listed in `missing-images`
        # report the registry's definitive not-found; refs in
        # `transient-images` fail like a network or rate-limit error.
        self.docker_trace = self.directory / "docker-trace"
        self.missing_images = self.directory / "missing-images"
        self.missing_images.write_text("", encoding="utf-8")
        self.transient_images = self.directory / "transient-images"
        self.transient_images.write_text("", encoding="utf-8")
        fake_docker = self.fake_bin / "docker"
        fake_docker.write_text(
            "#!/bin/sh\n"
            "set -eu\n"
            "[ \"$1 $2 $3\" = 'buildx imagetools inspect' ] || { printf 'unexpected docker invocation: %s\\n' \"$*\" >&2; exit 2; }\n"
            "printf '%s\\n' \"$4\" >> \"$FAKE_DOCKER_TRACE\"\n"
            "if grep -Fqx \"$4\" \"$FAKE_MISSING_IMAGES\"; then printf 'ERROR: docker.io/%s: not found\\n' \"$4\" >&2; exit 1; fi\n"
            "if grep -Fqx \"$4\" \"$FAKE_TRANSIENT_IMAGES\"; then printf 'ERROR: failed to do request: Head https://registry-1.docker.io/v2/: 429 Too Many Requests\\n' >&2; exit 1; fi\n"
            "printf '{\"digest\":\"sha256:%064d\"}\\n' 1\n",
            encoding="utf-8",
        )
        fake_docker.chmod(0o755)
        compose = (
            "services:\n"
            "  imgproxy:\n"
            "    image: darthsim/imgproxy:v3.26.0\n"
        ).encode()
        self.compose_content = base64.b64encode(compose).decode()

    def tearDown(self):
        self.temporary_directory.cleanup()

    def run_poller(
        self,
        service="realtime",
        max_dispatches_per_service="1",
        max_active_releases="12",
        docker_hub_api_base=None,
        compose_failure=False,
        validation_services=None,
        github_token="test-token",
    ):
        environment = {
            **os.environ,
            "PATH": f"{self.fake_bin}:{os.environ['PATH']}",
            "POLL_SERVICE": service,
            "SERVICE_RELEASE_REF": "main",
            "SERVICE_RELEASE_CONFIG": str(self.config),
            "FAKE_GH_TRACE": str(self.trace),
            "FAKE_PUBLISHED_RELEASES": str(self.published),
            "FAKE_RUNS_JSON": str(self.runs),
            "FAKE_UPSTREAM_RELEASES": str(self.upstream_releases),
            "FAKE_UPSTREAM_RELEASES_DIR": str(self.upstream_releases_dir),
            "FAKE_RELEASE_REPOS_TRACE": str(self.release_repos_trace),
            "FAKE_COMPOSE_CONTENT": self.compose_content,
            "FAKE_COMPOSE_FAILURE": "1" if compose_failure else "0",
            "FAKE_API_TRACE": str(self.api_trace),
            "FAKE_RUN_TRACE": str(self.run_trace),
            "FAKE_DOCKER_TRACE": str(self.docker_trace),
            "FAKE_MISSING_IMAGES": str(self.missing_images),
            "FAKE_TRANSIENT_IMAGES": str(self.transient_images),
        }
        if github_token is not None:
            environment["GH_TOKEN"] = github_token
        if max_dispatches_per_service is not None:
            environment["POLL_MAX_DISPATCHES_PER_SERVICE"] = str(
                max_dispatches_per_service
            )
        if max_active_releases is not None:
            environment["POLL_MAX_ACTIVE_RELEASES"] = str(max_active_releases)
        if docker_hub_api_base is not None:
            environment["DOCKER_HUB_API_BASE"] = docker_hub_api_base

        arguments = [str(POLLER)]
        if validation_services is not None:
            arguments += ["--validation-versions", *validation_services]
        return subprocess.run(
            arguments,
            text=True,
            capture_output=True,
            env=environment,
            check=False,
        )

    def run_validation(self, *services, **kwargs):
        # Validation selection is read-only: whatever the outcome, it must
        # neither list workflow runs nor dispatch a release.
        result = self.run_poller(validation_services=list(services), **kwargs)
        self.assertFalse(self.run_trace.exists(), "gh run must not be called")
        self.assertFalse(self.trace.exists(), "no workflow may be dispatched")
        return result

    def serve_docker_hub(self, names):
        class DockerHubHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps(
                    {
                        "count": len(names),
                        "next": None,
                        "previous": None,
                        "results": [{"name": name} for name in names],
                    }
                ).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), DockerHubHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        def stop():
            server.shutdown()
            server.server_close()
            thread.join()

        self.addCleanup(stop)
        return f"http://127.0.0.1:{server.server_port}/v2"

    def configure_compose_pin(self):
        self.config.write_text(
            json.dumps(
                {
                    "services": {
                        "imgproxy": {
                            "repository": "imgproxy/imgproxy",
                            "release_source": "github-compose",
                            "tag_pattern": r"^v[0-9]+\.[0-9]+\.[0-9]+$",
                            "compose_pin": {
                                "repository": "supabase/storage",
                                "ref": "master",
                                "path": ".docker/docker-compose-infra.yml",
                                "service": "imgproxy",
                                "image_repository": "darthsim/imgproxy",
                            },
                            "poll": True,
                        }
                    }
                }
            ),
            encoding="utf-8",
        )

    def test_compose_pin_dispatches_only_the_pinned_storage_image(self):
        self.configure_compose_pin()
        result = self.run_poller(service="imgproxy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=imgproxy -f version=v3.26.0"
            ],
        )
        self.assertEqual(
            self.api_trace.read_text(encoding="utf-8").strip(),
            "api repos/supabase/storage/contents/.docker/docker-compose-infra.yml?ref=master --jq .content",
        )

    def test_published_pinned_version_is_not_dispatched(self):
        self.configure_compose_pin()
        self.published.write_text(published_jsonl_from_lines("imgproxy-v3.26.0-r0\n"), encoding="utf-8")
        result = self.run_poller(service="imgproxy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.trace.exists())

    def test_active_pinned_version_is_not_dispatched(self):
        self.configure_compose_pin()
        self.runs.write_text(json.dumps([{"displayTitle": "Release imgproxy v3.26.0", "status": "in_progress"}]), encoding="utf-8")
        result = self.run_poller(service="imgproxy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.trace.exists())

    def test_malformed_or_multiline_compose_image_is_not_dispatched(self):
        self.configure_compose_pin()
        for image in ("other/imgproxy:v3.26.0", None, "darthsim/imgproxy:latest", "darthsim/imgproxy:v3.27.0-rc1", "darthsim/imgproxy:v3.26.0\nother"):
            image_yaml = "" if image is None else json.dumps(image)
            self.compose_content = base64.b64encode((f"services:\n  imgproxy:\n    {('image: ' + image_yaml) if image is not None else 'environment: {}'}\n").encode()).decode()
            result = self.run_poller(service="imgproxy")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(self.trace.exists())

    def test_compose_pin_api_failure_skips_without_dispatch(self):
        self.configure_compose_pin()
        result = self.run_poller(service="imgproxy", compose_failure=True)
        self.assertEqual(result.returncode, 0)
        self.assertFalse(self.trace.exists())
        self.assertIn("pinned Compose image", result.stderr)

    def test_validation_rejects_missing_compose_pin(self):
        config = {
            "services": {
                "imgproxy": {
                    "repository": "imgproxy/imgproxy",
                    "release_source": "github-compose",
                    "tag_pattern": r"^v[0-9]+\.[0-9]+\.[0-9]+$",
                    "poll": True,
                }
            }
        }
        self.config.write_text(json.dumps(config), encoding="utf-8")
        result = subprocess.run(
            [str(POLLER), "--validate-config"],
            text=True,
            capture_output=True,
            env={**os.environ, "SERVICE_RELEASE_CONFIG": str(self.config)},
            check=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("compose_pin", result.stderr)

    def test_validation_requires_a_matching_floor_for_polled_services(self):
        config = json.loads(self.config.read_text(encoding="utf-8"))
        del config["services"]["realtime"]["release_floor"]
        self.config.write_text(json.dumps(config), encoding="utf-8")

        result = subprocess.run(
            [str(POLLER), "--validate-config"],
            text=True,
            capture_output=True,
            env={**os.environ, "SERVICE_RELEASE_CONFIG": str(self.config)},
            check=False,
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("release_floor", result.stderr)

    def test_dispatches_oldest_missing_release_instead_of_only_latest(self):
        result = self.run_poller()

        self.assertEqual(result.returncode, 0, result.stderr)
        trace_lines = self.trace.read_text(encoding="utf-8").splitlines()
        self.assertEqual(
            trace_lines,
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.0"
            ],
        )
        self.assertNotIn("force", trace_lines[0])

    def test_legacy_release_without_revision_still_dispatches(self):
        self.published.write_text(published_jsonl_from_lines("realtime-v2.128.0\n"), encoding="utf-8")

        result = self.run_poller()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.0"
            ],
        )

    def test_revision_release_is_treated_as_published(self):
        self.published.write_text(published_jsonl_from_lines("realtime-v2.128.0-r0\n"), encoding="utf-8")

        result = self.run_poller()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.1"
            ],
        )

    def test_draft_revision_release_is_not_treated_as_published(self):
        self.published.write_text(published_records([draft_tag("realtime-v2.128.0-r0")]), encoding="utf-8")

        result = self.run_poller()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.0"
            ],
        )

    def test_revision_match_does_not_collide_on_tag_prefix(self):
        self.upstream_releases.write_text(
            "v2.128.10\nv2.128.1\n",
            encoding="utf-8",
        )
        config = json.loads(self.config.read_text(encoding="utf-8"))
        config["services"]["realtime"]["release_floor"] = "v2.128.1"
        self.config.write_text(json.dumps(config), encoding="utf-8")
        # A revision release exists only for v2.128.10; a naive substring or
        # prefix check would mistake it for a release of v2.128.1.
        self.published.write_text(published_jsonl_from_lines("realtime-v2.128.10-r0\n"), encoding="utf-8")

        result = self.run_poller(max_dispatches_per_service=None, max_active_releases=None)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.1"
            ],
        )

    def test_recent_unsuccessful_completion_cools_from_updated_time(self):
        self.runs.write_text(
            json.dumps(
                [
                    {
                        "displayTitle": "Release realtime v2.128.0",
                        "status": "completed",
                        "conclusion": "failure",
                        "createdAt": "2000-01-01T00:00:00Z",
                        "updatedAt": "2999-01-01T00:00:00Z",
                    }
                ]
            ),
            encoding="utf-8",
        )

        result = self.run_poller()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.1"
            ],
        )

    def test_recent_success_waits_for_release_publication_without_long_cooldown(self):
        self.runs.write_text(
            json.dumps(
                [
                    {
                        "displayTitle": "Release realtime v2.128.0",
                        "status": "completed",
                        "conclusion": "success",
                        "createdAt": "2000-01-01T00:00:00Z",
                        "updatedAt": "2999-01-01T00:00:00Z",
                    }
                ]
            ),
            encoding="utf-8",
        )

        result = self.run_poller()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.1"
            ],
        )

    def test_success_without_release_is_retryable_after_publication_grace(self):
        one_hour_ago = (
            datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=1)
        ).isoformat().replace("+00:00", "Z")
        self.runs.write_text(
            json.dumps(
                [
                    {
                        "displayTitle": "Release realtime v2.128.0",
                        "status": "completed",
                        "conclusion": "success",
                        "createdAt": "2000-01-01T00:00:00Z",
                        "updatedAt": one_hour_ago,
                    }
                ]
            ),
            encoding="utf-8",
        )

        result = self.run_poller()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.0"
            ],
        )

    def test_unsuccessful_run_is_retryable_after_six_hours(self):
        seven_hours_ago = (
            datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=7)
        ).isoformat().replace("+00:00", "Z")
        self.runs.write_text(
            json.dumps(
                [
                    {
                        "displayTitle": "Release realtime v2.128.0",
                        "status": "completed",
                        "conclusion": "timed_out",
                        "createdAt": "2000-01-01T00:00:00Z",
                        "updatedAt": seven_hours_ago,
                    }
                ]
            ),
            encoding="utf-8",
        )

        result = self.run_poller()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.0"
            ],
        )

    def test_reconciles_by_version_when_upstream_feed_is_not_version_ordered(self):
        self.upstream_releases.write_text(
            "v2.129.0\nv2.128.0\nv2.128.3\nv2.128.2\nv2.128.1\n",
            encoding="utf-8",
        )
        self.published.write_text(published_jsonl_from_lines("realtime-v2.128.0-r0\n"), encoding="utf-8")

        result = self.run_poller()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.1"
            ],
        )

    def test_dispatches_three_missing_releases_per_service_by_default(self):
        result = self.run_poller(
            max_dispatches_per_service=None,
            max_active_releases=None,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.0",
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.1",
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.2",
            ],
        )

    def test_global_capacity_counts_active_and_new_release_workflows(self):
        self.runs.write_text(
            json.dumps(
                [
                    {
                        "displayTitle": f"Release auth v1.0.{index}",
                        "status": "in_progress",
                        "conclusion": "",
                        "createdAt": "2999-01-01T00:00:00Z",
                        "updatedAt": "2999-01-01T00:00:00Z",
                    }
                    for index in range(10)
                ]
            ),
            encoding="utf-8",
        )

        result = self.run_poller(
            max_dispatches_per_service=None,
            max_active_releases=None,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.0",
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=realtime -f version=v2.128.1",
            ],
        )

    def test_global_capacity_stops_dispatch_when_twelve_releases_are_active(self):
        self.runs.write_text(
            json.dumps(
                [
                    {
                        "displayTitle": f"Release auth v1.0.{index}",
                        "status": "in_progress",
                        "conclusion": "",
                        "createdAt": "2999-01-01T00:00:00Z",
                        "updatedAt": "2999-01-01T00:00:00Z",
                    }
                    for index in range(12)
                ]
            ),
            encoding="utf-8",
        )

        result = self.run_poller(
            max_dispatches_per_service=None,
            max_active_releases=None,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.trace.exists())
        self.assertIn("global active release limit", result.stdout)

    def test_validation_rejects_dockerhub_source_ref_patterns_without_one_capture_group(self):
        config = json.loads(self.config.read_text(encoding="utf-8"))
        config["services"]["realtime"].update(
            {
                "release_source": "dockerhub",
                "image_repository": "supabase/realtime",
                "source_ref_tag_pattern": r"-sha-[0-9a-f]{7}$",
            }
        )
        self.config.write_text(json.dumps(config), encoding="utf-8")

        result = subprocess.run(
            [str(POLLER), "--validate-config"],
            text=True,
            capture_output=True,
            env={**os.environ, "SERVICE_RELEASE_CONFIG": str(self.config)},
            check=False,
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("source_ref_tag_pattern", result.stderr)

    def test_validation_rejects_release_line_outside_service_pattern(self):
        config = json.loads(self.config.read_text(encoding="utf-8"))
        config["services"]["realtime"].update(
            {"release_source": "dockerhub", "image_repository": "supabase/realtime"}
        )
        config["services"]["realtime"]["release_lines"] = [
            {"tag_pattern": r"^x[0-9]+$", "release_floor": "x1"}
        ]
        self.config.write_text(json.dumps(config), encoding="utf-8")

        result = subprocess.run(
            [str(POLLER), "--validate-config"],
            text=True,
            capture_output=True,
            env={**os.environ, "SERVICE_RELEASE_CONFIG": str(self.config)},
            check=False,
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("service tag_pattern", result.stderr)

    def validate_config(self):
        return subprocess.run(
            [str(POLLER), "--validate-config"],
            text=True,
            capture_output=True,
            env={**os.environ, "SERVICE_RELEASE_CONFIG": str(self.config)},
            check=False,
        )

    def test_validation_accepts_release_lines_with_repository_for_github_services(self):
        config = json.loads(self.config.read_text(encoding="utf-8"))
        config["services"]["realtime"]["release_lines"] = [
            {
                "tag_pattern": r"^v[0-9]+\.[0-9]+\.[0-9]+$",
                "release_floor": "v2.128.0",
                "repository": "supabase/realtime",
            }
        ]
        self.config.write_text(json.dumps(config), encoding="utf-8")

        result = self.validate_config()

        self.assertEqual(result.returncode, 0, result.stderr)

    def test_validation_rejects_line_repository_for_docker_hub_services(self):
        production_config = json.loads(
            (ROOT / ".github" / "service-release-sources.json").read_text(
                encoding="utf-8"
            )
        )
        postgres = production_config["services"]["postgres"]
        postgres["release_lines"][0]["repository"] = "supabase/postgres"
        self.config.write_text(
            json.dumps({"services": {"postgres": postgres}}), encoding="utf-8"
        )

        result = self.validate_config()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires GitHub releases", result.stderr)

    def test_validation_rejects_malformed_line_repository(self):
        config = json.loads(self.config.read_text(encoding="utf-8"))
        config["services"]["realtime"]["release_lines"] = [
            {
                "tag_pattern": r"^v[0-9]+\.[0-9]+\.[0-9]+$",
                "release_floor": "v2.128.0",
                "repository": "not-a-repo",
            }
        ]
        self.config.write_text(json.dumps(config), encoding="utf-8")

        result = self.validate_config()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid release_lines[0].repository", result.stderr)

    def test_postgres_discovers_only_published_docker_tags(self):
        production_config = json.loads(
            (ROOT / ".github" / "service-release-sources.json").read_text(
                encoding="utf-8"
            )
        )
        self.config.write_text(
            json.dumps(
                {
                    "services": {
                        "postgres": production_config["services"]["postgres"]
                    }
                }
            ),
            encoding="utf-8",
        )
        self.upstream_releases.write_text(
            "17.10.1.001\n17.6.1.15799999\n17.6.1.159\n",
            encoding="utf-8",
        )
        self.published.write_text(
            published_jsonl_from_lines(
                "postgres-15.14.1.177-r0\npostgres-17.6.1.177-r0\npostgres-17.9.0.028-orioledb-r0\n"
            ),
            encoding="utf-8",
        )

        class DockerHubHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps(
                    {
                        "count": 3,
                        "next": None,
                        "previous": None,
                        "results": [
                            {"name": "15.14.1.177"},
                            {"name": "17.6.1.177"},
                            {"name": "17.6.1.900"},
                            {"name": "17.9.0.028-orioledb"},
                        ],
                    }
                ).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), DockerHubHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = self.run_poller(
                service="postgres",
                docker_hub_api_base=f"http://127.0.0.1:{server.server_port}/v2",
            )
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgres -f version=17.6.1.900"
            ],
        )

    def test_postgres_reconciles_both_major_lines_from_floor_in_version_order(self):
        production_config = json.loads(
            (ROOT / ".github" / "service-release-sources.json").read_text(
                encoding="utf-8"
            )
        )
        self.config.write_text(
            json.dumps(
                {
                    "services": {
                        "postgres": production_config["services"]["postgres"]
                    }
                }
            ),
            encoding="utf-8",
        )
        # The server deliberately includes an architecture/suffixed tag and
        # pre-floor PG15/PG17 tags. Only canonical tags at or above each
        # line's floor are eligible; already-published tags are skipped.
        class DockerHubHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps(
                    {
                        "count": 10,
                        "next": None,
                        "previous": None,
                        "results": [
                            {"name": "17.6.1.178"},
                            {"name": "15.14.1.179"},
                            {"name": "15.14.1.177-arm64"},
                            {"name": "15.14.1.176"},
                            {"name": "17.6.1.176"},
                            {"name": "17.4.1.004"},
                            {"name": "17.6.1.177"},
                            {"name": "15.14.1.178"},
                            {"name": "15.14.1.177"},
                            {"name": "17.6.1.179"},
                            {"name": "17.9.0.028-orioledb"},
                        ],
                    }
                ).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        self.published.write_text(
            published_jsonl_from_lines(
                "postgres-15.14.1.177-r0\npostgres-17.6.1.177-r0\npostgres-17.9.0.028-orioledb-r0\n"
            ),
            encoding="utf-8",
        )
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), DockerHubHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = self.run_poller(
                service="postgres",
                max_dispatches_per_service="3",
                docker_hub_api_base=f"http://127.0.0.1:{server.server_port}/v2",
            )
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgres -f version=15.14.1.178",
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgres -f version=17.6.1.178",
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgres -f version=15.14.1.179",
            ],
        )

    def test_postgres_orioledb_line_shares_the_dispatch_budget(self):
        production_config = json.loads(
            (ROOT / ".github" / "service-release-sources.json").read_text(
                encoding="utf-8"
            )
        )
        self.config.write_text(
            json.dumps(
                {
                    "services": {
                        "postgres": production_config["services"]["postgres"]
                    }
                }
            ),
            encoding="utf-8",
        )

        class DockerHubHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps(
                    {
                        "count": 12,
                        "next": None,
                        "previous": None,
                        "results": [
                            {"name": "15.14.1.177"},
                            {"name": "15.14.1.178"},
                            {"name": "15.14.1.179"},
                            {"name": "15.1.0.150-orioledb"},
                            {"name": "17.6.1.177"},
                            {"name": "17.6.1.178"},
                            {"name": "17.6.1.179"},
                            {"name": "17.9.0.028-orioledb"},
                            {"name": "17.9.0.029-orioledb"},
                            {"name": "17.9.0.028-orioledb_arm64"},
                            {"name": "17.9.0.028-orioledb-multigres"},
                        ],
                    }
                ).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        self.published.write_text(
            published_jsonl_from_lines(
                "postgres-15.14.1.177-r0\npostgres-17.6.1.177-r0\npostgres-17.9.0.028-orioledb-r0\n"
            ),
            encoding="utf-8",
        )
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), DockerHubHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = self.run_poller(
                service="postgres",
                max_dispatches_per_service="3",
                docker_hub_api_base=f"http://127.0.0.1:{server.server_port}/v2",
            )
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgres -f version=15.14.1.178",
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgres -f version=17.6.1.178",
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgres -f version=17.9.0.029-orioledb",
            ],
        )

    def test_postgres_dispatch_cap_skips_published_and_cooling_prefixes(self):
        production_config = json.loads(
            (ROOT / ".github" / "service-release-sources.json").read_text(
                encoding="utf-8"
            )
        )
        self.config.write_text(
            json.dumps(
                {
                    "services": {
                        "postgres": production_config["services"]["postgres"]
                    }
                }
            ),
            encoding="utf-8",
        )
        self.published.write_text(
            published_jsonl_from_lines("postgres-15.14.1.177-r0\n"), encoding="utf-8"
        )
        self.runs.write_text(
            json.dumps(
                [
                    {
                        "displayTitle": "Release postgres 15.14.1.178",
                        "status": "completed",
                        "conclusion": "failure",
                        "createdAt": "2000-01-01T00:00:00Z",
                        "updatedAt": "2999-01-01T00:00:00Z",
                    }
                ]
            ),
            encoding="utf-8",
        )

        class DockerHubHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps(
                    {
                        "count": 8,
                        "next": None,
                        "previous": None,
                        "results": [
                            {"name": "15.14.1.177"},
                            {"name": "15.14.1.178"},
                            {"name": "15.14.1.179"},
                            {"name": "17.6.1.177"},
                            {"name": "17.6.1.178"},
                            {"name": "17.6.1.179"},
                            {"name": "17.9.0.028-orioledb"},
                        ],
                    }
                ).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), DockerHubHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = self.run_poller(
                service="postgres",
                max_dispatches_per_service="3",
                docker_hub_api_base=f"http://127.0.0.1:{server.server_port}/v2",
            )
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("already published as a revision of 15.14.1.177", result.stdout)
        self.assertIn("cooling down", result.stdout)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgres -f version=15.14.1.179",
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgres -f version=17.6.1.177",
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgres -f version=17.9.0.028-orioledb",
            ],
        )

    def test_postgres_reconciliation_rejects_overlapping_release_lines(self):
        production_config = json.loads(
            (ROOT / ".github" / "service-release-sources.json").read_text(
                encoding="utf-8"
            )
        )
        config = production_config["services"]["postgres"]
        config["release_lines"][1] = {
            "tag_pattern": r"^15\.[0-9]+\.[0-9]+\.[0-9]{3}$",
            "release_floor": "15.14.1.160",
        }
        self.config.write_text(json.dumps({"services": {"postgres": config}}), encoding="utf-8")
        self.published.write_text(published_jsonl_from_lines("postgres-15.14.1.159-r0\n"), encoding="utf-8")

        class DockerHubHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps(
                    {
                        "count": 2,
                        "next": None,
                        "previous": None,
                        "results": [
                            {"name": "15.14.1.159"},
                            {"name": "15.14.1.160"},
                        ],
                    }
                ).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), DockerHubHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = self.run_poller(
                service="postgres",
                docker_hub_api_base=f"http://127.0.0.1:{server.server_port}/v2",
            )
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.trace.exists())
        self.assertIn("matched 2 release lines", result.stderr)


    def configure_storage(self):
        self.config.write_text(
            json.dumps(
                {
                    "services": {
                        "storage": {
                            "repository": "supabase/storage",
                            "tag_pattern": r"^v[0-9]+\.[0-9]+\.[0-9]+$",
                            "release_floor": "v1.84.15",
                            "poll": True,
                        }
                    }
                }
            ),
            encoding="utf-8",
        )
        self.upstream_releases.write_text(
            "v1.84.18\nv1.84.17\nv1.84.16\nv1.84.15\n", encoding="utf-8"
        )

    def test_identity_service_waits_for_missing_upstream_image(self):
        self.configure_storage()
        self.missing_images.write_text(
            "supabase/storage-api:v1.84.16\nsupabase/storage-api:v1.84.18\n",
            encoding="utf-8",
        )
        result = self.run_poller(service="storage", max_dispatches_per_service="2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "storage v1.84.16: waiting for upstream image supabase/storage-api:v1.84.16",
            result.stdout,
        )
        # The cap is reached before v1.84.18, so it is not even checked.
        self.assertNotIn(
            "supabase/storage-api:v1.84.18",
            self.docker_trace.read_text(encoding="utf-8"),
        )
        # Waiting tags cost no dispatch slot: both slots go to present images.
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=storage -f version=v1.84.15",
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=storage -f version=v1.84.17",
            ],
        )

    def test_identity_service_dispatches_when_upstream_image_exists(self):
        self.configure_storage()
        result = self.run_poller(service="storage", max_dispatches_per_service="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("waiting for upstream image", result.stdout)
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=storage -f version=v1.84.15"
            ],
        )
        self.assertEqual(
            self.docker_trace.read_text(encoding="utf-8").splitlines(),
            ["supabase/storage-api:v1.84.15"],
        )

    def test_identity_service_skips_the_poll_on_transient_registry_error(self):
        self.configure_storage()
        self.transient_images.write_text(
            "supabase/storage-api:v1.84.15\n", encoding="utf-8"
        )
        result = self.run_poller(service="storage", max_dispatches_per_service="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "::warning::could not check upstream image supabase/storage-api:v1.84.15 "
            "for storage v1.84.15",
            result.stderr,
        )
        self.assertIn("429 Too Many Requests", result.stderr)
        self.assertNotIn("waiting for upstream image", result.stdout)
        # The failed check is not a dispatch: the next tag still goes out.
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=storage -f version=v1.84.16"
            ],
        )

    def test_identity_image_check_skips_filtered_tags_and_non_identity_services(self):
        self.configure_storage()
        self.published.write_text(
            published_jsonl_from_lines("storage-v1.84.15-r0\n"), encoding="utf-8"
        )
        result = self.run_poller(service="storage", max_dispatches_per_service="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.docker_trace.read_text(encoding="utf-8").splitlines(),
            ["supabase/storage-api:v1.84.16"],
        )

        self.docker_trace.unlink()
        result = self.run_poller(service="realtime", max_dispatches_per_service="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.docker_trace.exists())

    def test_postgres_waits_for_missing_orioledb_image(self):
        production_config = json.loads(
            (ROOT / ".github" / "service-release-sources.json").read_text(
                encoding="utf-8"
            )
        )
        self.config.write_text(
            json.dumps(
                {"services": {"postgres": production_config["services"]["postgres"]}}
            ),
            encoding="utf-8",
        )
        self.published.write_text(
            published_jsonl_from_lines(
                "postgres-15.14.1.177-r0\npostgres-17.6.1.177-r0\n"
            ),
            encoding="utf-8",
        )
        self.missing_images.write_text(
            "supabase/postgres:17.9.0.028-orioledb\n", encoding="utf-8"
        )

        class DockerHubHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps(
                    {
                        "count": 3,
                        "next": None,
                        "previous": None,
                        "results": [
                            {"name": "15.14.1.177"},
                            {"name": "17.6.1.177"},
                            {"name": "17.9.0.028-orioledb"},
                        ],
                    }
                ).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), DockerHubHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = self.run_poller(
                service="postgres",
                docker_hub_api_base=f"http://127.0.0.1:{server.server_port}/v2",
            )
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "postgres 17.9.0.028-orioledb: waiting for upstream image "
            "supabase/postgres:17.9.0.028-orioledb",
            result.stdout,
        )
        self.assertFalse(self.trace.exists())
    def test_validation_selects_the_floor_and_newest_unpublished_version(self):
        result = self.run_validation("realtime")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            ["realtime\tv2.128.0", "realtime\tv2.129.0"],
        )
        # A published revision of the newest tag moves the pick to the newest
        # tag that still has no release.
        self.published.write_text(
            published_jsonl_from_lines("realtime-v2.129.0-r1\nrealtime-v2.128.0-r0\n"),
            encoding="utf-8",
        )
        result = self.run_validation("realtime")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            ["realtime\tv2.128.0", "realtime\tv2.128.3"],
        )

    def test_validation_with_everything_published_takes_floor_and_newest(self):
        self.published.write_text(
            published_jsonl_from_lines(
                "".join(
                    f"realtime-{version}-r0\n"
                    for version in (
                        "v2.129.0",
                        "v2.128.3",
                        "v2.128.2",
                        "v2.128.1",
                        "v2.128.0",
                    )
                )
            ),
            encoding="utf-8",
        )
        result = self.run_validation("realtime")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            ["realtime\tv2.128.0", "realtime\tv2.129.0"],
        )

    def test_validation_deduplicates_when_floor_is_the_only_version(self):
        self.upstream_releases.write_text("v2.128.0\n", encoding="utf-8")
        result = self.run_validation("realtime")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["realtime\tv2.128.0"])
        self.assertFalse(self.docker_trace.exists())

    def test_validation_orders_services_by_argument_and_deduplicates(self):
        self.configure_storage()
        config = json.loads(self.config.read_text(encoding="utf-8"))
        config["services"]["realtime"] = {
            "repository": "supabase/realtime",
            "tag_pattern": r"^v[0-9]+\.[0-9]+\.[0-9]+$",
            "release_floor": "v1.84.15",
            "poll": True,
        }
        self.config.write_text(json.dumps(config), encoding="utf-8")
        result = self.run_validation("storage", "realtime", "storage")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "storage\tv1.84.15",
                "storage\tv1.84.18",
                "realtime\tv1.84.15",
                "realtime\tv1.84.18",
            ],
        )

    def test_validation_identity_service_skips_newest_without_upstream_image(self):
        self.configure_storage()
        self.missing_images.write_text(
            "supabase/storage-api:v1.84.18\n", encoding="utf-8"
        )
        result = self.run_validation("storage")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            ["storage\tv1.84.15", "storage\tv1.84.17"],
        )
        self.assertEqual(
            self.docker_trace.read_text(encoding="utf-8").splitlines(),
            ["supabase/storage-api:v1.84.18", "supabase/storage-api:v1.84.17"],
        )

    def test_validation_falls_back_to_newest_published_when_no_backlog_tag_has_its_image(self):
        # storage v1.105.0: tagged upstream before its image reached Docker
        # Hub, with every older version already published.
        self.configure_storage()
        self.published.write_text(
            published_jsonl_from_lines(
                "".join(f"storage-v1.84.{patch}-r0\n" for patch in (15, 16, 17))
            ),
            encoding="utf-8",
        )
        self.missing_images.write_text(
            "supabase/storage-api:v1.84.18\n", encoding="utf-8"
        )
        result = self.run_validation("storage")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            ["storage\tv1.84.15", "storage\tv1.84.17"],
        )
        self.assertEqual(
            self.docker_trace.read_text(encoding="utf-8").splitlines(),
            ["supabase/storage-api:v1.84.18"],
        )

    def test_validation_validates_the_floor_alone_when_nothing_can_build(self):
        self.configure_storage()
        self.missing_images.write_text(
            "".join(
                f"supabase/storage-api:v1.84.{patch}\n" for patch in (16, 17, 18)
            ),
            encoding="utf-8",
        )
        result = self.run_validation("storage")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["storage\tv1.84.15"])

    def configure_postgrest(self):
        # PostgREST is not an identity service, but its linux artifact is
        # extracted from the upstream image (ARTIFACT_BACKEND=image).
        self.config.write_text(
            json.dumps(
                {
                    "services": {
                        "postgrest": {
                            "repository": "PostgREST/postgrest",
                            "tag_pattern": r"^v[0-9]+\.[0-9]+$",
                            "release_floor": "v14.15",
                            "poll": True,
                        }
                    }
                }
            ),
            encoding="utf-8",
        )
        self.upstream_releases.write_text("v14.16\nv14.15\n", encoding="utf-8")
        self.missing_images.write_text("postgrest/postgrest:v14.16\n", encoding="utf-8")

    def configure_postgrest_lines(self):
        # The production entry: upstream PostgREST owns the even majors and
        # Supabase's fork the odd ones, each from its own floor.
        production_config = json.loads(
            (ROOT / ".github" / "service-release-sources.json").read_text(
                encoding="utf-8"
            )
        )
        self.config.write_text(
            json.dumps(
                {"services": {"postgrest": production_config["services"]["postgrest"]}}
            ),
            encoding="utf-8",
        )
        self.write_repository_releases(
            "PostgREST/postgrest", ["v16.3", "v16.2", "v16.1", "v14.18"]
        )
        self.write_repository_releases(
            "supabase/postgrest",
            ["v17.2", "v17.1", "v17.0", "v15.4", "v14.5.1", "v14.10"],
        )

    def write_repository_releases(self, repository, tags):
        (self.upstream_releases_dir / repository.replace("/", "__")).write_text(
            "".join(f"{tag}\n" for tag in tags), encoding="utf-8"
        )

    def dispatched_versions(self):
        if not self.trace.exists():
            return []
        return sorted(
            line.rsplit("-f version=", 1)[1]
            for line in self.trace.read_text(encoding="utf-8").splitlines()
        )

    def test_postgrest_dispatches_each_release_line_from_its_own_repository(self):
        self.configure_postgrest_lines()
        result = self.run_poller(service="postgrest", max_dispatches_per_service="10")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            self.dispatched_versions(), ["v16.2", "v16.3", "v17.1", "v17.2"]
        )
        for line in self.trace.read_text(encoding="utf-8").splitlines():
            self.assertIn("-f service=postgrest -f version=v1", line)
        self.assertEqual(
            sorted(set(self.release_repos_trace.read_text(encoding="utf-8").split())),
            ["PostgREST__postgrest", "supabase__postgrest"],
        )
        docker_trace = self.docker_trace.read_text(encoding="utf-8").splitlines()
        for image in (
            "supabase/postgrest:v17.1-middleware",
            "supabase/postgrest:v17.2-middleware",
            "postgrest/postgrest:v16.2",
            "postgrest/postgrest:v16.3",
        ):
            self.assertIn(image, docker_trace)

    def test_postgrest_reports_a_published_fork_release_without_dispatching_it(self):
        self.configure_postgrest_lines()
        self.published.write_text(
            published_jsonl_from_lines("postgrest-v17.1-r0\n"), encoding="utf-8"
        )
        result = self.run_poller(service="postgrest", max_dispatches_per_service="10")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "postgrest is already published as a revision of v17.1", result.stdout
        )
        self.assertEqual(self.dispatched_versions(), ["v16.2", "v16.3", "v17.2"])

    def test_postgrest_waits_for_a_missing_fork_image(self):
        self.configure_postgrest_lines()
        self.missing_images.write_text(
            "supabase/postgrest:v17.2-middleware\n", encoding="utf-8"
        )
        result = self.run_poller(service="postgrest", max_dispatches_per_service="10")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "waiting for upstream image supabase/postgrest:v17.2-middleware",
            result.stdout,
        )
        self.assertEqual(self.dispatched_versions(), ["v16.2", "v16.3", "v17.1"])

    def test_postgrest_skips_the_service_when_the_fork_floor_is_missing(self):
        self.configure_postgrest_lines()
        self.write_repository_releases(
            "supabase/postgrest", ["v17.2", "v17.0", "v15.4", "v14.10"]
        )
        result = self.run_poller(service="postgrest", max_dispatches_per_service="10")
        self.assertFalse(self.trace.exists(), "no workflow may be dispatched")
        self.assertIn(
            "release floor v17.1 was not found in supabase/postgrest",
            result.stderr,
        )

    def test_validation_fails_when_the_fork_floor_is_missing(self):
        self.configure_postgrest_lines()
        self.write_repository_releases(
            "supabase/postgrest", ["v17.2", "v17.0", "v15.4", "v14.10"]
        )
        result = self.run_validation("postgrest")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn(
            "release floor v17.1 was not found in supabase/postgrest",
            result.stderr,
        )

    def test_validation_selects_a_floor_and_newest_per_postgrest_line(self):
        self.configure_postgrest_lines()
        result = self.run_validation("postgrest")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "postgrest\tv16.2",
                "postgrest\tv16.3",
                "postgrest\tv17.1",
                "postgrest\tv17.2",
            ],
        )

    def test_validation_image_backend_service_skips_tag_without_upstream_image(self):
        self.configure_postgrest()
        result = self.run_validation("postgrest")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["postgrest\tv14.15"])
        self.assertIn(
            "postgrest/postgrest:v14.16",
            self.docker_trace.read_text(encoding="utf-8").splitlines(),
        )

    def test_image_backend_service_waits_for_missing_upstream_image(self):
        self.configure_postgrest()
        result = self.run_poller(service="postgrest", max_dispatches_per_service="2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "postgrest v14.16: waiting for upstream image postgrest/postgrest:v14.16",
            result.stdout,
        )
        self.assertEqual(
            self.trace.read_text(encoding="utf-8").splitlines(),
            [
                "workflow run service-release.yml --repo supabase/slim-services "
                "--ref main -f service=postgrest -f version=v14.15",
            ],
        )

    def test_validation_identity_service_with_everything_published_checks_no_image(self):
        self.configure_storage()
        self.published.write_text(
            published_jsonl_from_lines(
                "".join(
                    f"storage-v1.84.{patch}-r0\n" for patch in (15, 16, 17, 18)
                )
            ),
            encoding="utf-8",
        )
        result = self.run_validation("storage")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            ["storage\tv1.84.15", "storage\tv1.84.18"],
        )
        self.assertFalse(self.docker_trace.exists())

    def test_validation_fails_when_the_upstream_image_state_is_unknown(self):
        self.configure_storage()
        self.transient_images.write_text(
            "supabase/storage-api:v1.84.18\n", encoding="utf-8"
        )
        result = self.run_validation("storage")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("429 Too Many Requests", result.stderr)

    def test_validation_selects_a_floor_and_newest_per_release_line(self):
        production_config = json.loads(
            (ROOT / ".github" / "service-release-sources.json").read_text(
                encoding="utf-8"
            )
        )
        self.config.write_text(
            json.dumps(
                {"services": {"postgres": production_config["services"]["postgres"]}}
            ),
            encoding="utf-8",
        )
        self.published.write_text(
            published_jsonl_from_lines(
                "postgres-15.14.1.177-r0\npostgres-17.6.1.177-r0\npostgres-17.9.0.028-orioledb-r0\n"
            ),
            encoding="utf-8",
        )
        docker_hub = self.serve_docker_hub(
            [
                "17.6.1.178",
                "15.14.1.179",
                "15.14.1.177-arm64",
                "15.14.1.176",
                "17.6.1.176",
                "17.6.1.177",
                "15.14.1.178",
                "15.14.1.177",
                "17.6.1.179",
                "17.9.0.028-orioledb",
            ]
        )
        # The newest PG17 image is not published yet, so that line falls back
        # to the next older unpublished tag; the orioledb line has a single,
        # already published version, so floor and newest coincide.
        self.missing_images.write_text(
            "supabase/postgres:17.6.1.179\n", encoding="utf-8"
        )
        result = self.run_validation("postgres", docker_hub_api_base=docker_hub)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            result.stdout.splitlines(),
            [
                "postgres\t15.14.1.177",
                "postgres\t15.14.1.179",
                "postgres\t17.6.1.177",
                "postgres\t17.6.1.178",
                "postgres\t17.9.0.028-orioledb",
            ],
        )

    def test_validation_selects_the_single_pinned_compose_version(self):
        self.configure_compose_pin()
        result = self.run_validation("imgproxy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["imgproxy\tv3.26.0"])
        self.published.write_text(
            published_jsonl_from_lines("imgproxy-v3.26.0-r2\n"), encoding="utf-8"
        )
        result = self.run_validation("imgproxy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["imgproxy\tv3.26.0"])

    def configure_external(self):
        self.config.write_text(
            json.dumps(
                {
                    "services": {
                        "mailpit": {
                            "repository": "axllent/mailpit",
                            "tag_pattern": r"^v[0-9]+\.[0-9]+\.[0-9]+$",
                            "external_release_descriptor": "services/mailpit/external-release.json",
                            "poll": False,
                        }
                    }
                }
            ),
            encoding="utf-8",
        )

    def test_validation_selects_the_newest_published_version_of_external_services(self):
        self.configure_external()
        self.published.write_text(
            published_jsonl_from_lines(
                "mailpit-v1.9.0-r3\nmailpit-v1.28.0-r0\nmailpit-v1.28.0-r1\n"
                "mailpit-v1.30.0\nmailpit-v1.31.0-r0-rc\nmailpit-extra-v9.0.0-r0\n"
            ),
            encoding="utf-8",
        )
        result = self.run_validation("mailpit")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["mailpit\tv1.28.0"])
        self.assertFalse(self.docker_trace.exists())

    def test_validation_fails_when_external_service_is_unpublished(self):
        self.configure_external()
        self.published.write_text(
            published_jsonl_from_lines(
                "mailpit-v1.28.0-r0-draft\nrealtime-v2.128.0-r0\n"
            ),
            encoding="utf-8",
        )
        result = self.run_validation("mailpit")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("no published release of mailpit", result.stderr)
        self.assertIn("cannot select validation versions for mailpit", result.stderr)

    def test_validation_rejects_unknown_services(self):
        result = self.run_validation("realtime", "nonesuch")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("unknown service: nonesuch", result.stderr)

    def test_validation_requires_services_and_a_token(self):
        result = self.run_validation()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("at least one service", result.stderr)
        result = self.run_validation("realtime", github_token=None)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("GH_TOKEN is required", result.stderr)

    def test_validation_fails_where_the_normal_poll_continues(self):
        # Each branch below is a path the normal poll logs and skips; skipping
        # a service during validation would let it go unvalidated.
        def assert_fails_only_in_validation(service, **kwargs):
            normal = self.run_poller(service=service, **kwargs)
            self.assertEqual(normal.returncode, 0, normal.stderr)
            self.assertIn("continuing", normal.stderr)
            self.assertFalse(self.trace.exists())
            self.run_trace.unlink()
            validation = self.run_validation(service, **kwargs)
            self.assertNotEqual(validation.returncode, 0)
            self.assertEqual(validation.stdout, "")

        # Upstream query failure.
        self.upstream_releases.unlink()
        assert_fails_only_in_validation("realtime")
        # Floor missing from the upstream releases.
        self.upstream_releases.write_text("v2.129.0\nv2.128.3\n", encoding="utf-8")
        assert_fails_only_in_validation("realtime")
        # Compose resolution failure.
        self.configure_compose_pin()
        assert_fails_only_in_validation("imgproxy", compose_failure=True)
        # Docker Hub reconciliation failure (nothing listens on the port).
        production_config = json.loads(
            (ROOT / ".github" / "service-release-sources.json").read_text(
                encoding="utf-8"
            )
        )
        self.config.write_text(
            json.dumps(
                {"services": {"studio": production_config["services"]["studio"]}}
            ),
            encoding="utf-8",
        )
        assert_fails_only_in_validation(
            "studio", docker_hub_api_base="http://127.0.0.1:9/v2"
        )


if __name__ == "__main__":
    unittest.main()
PY
