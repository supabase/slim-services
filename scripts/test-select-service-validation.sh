#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 - "$ROOT_DIR" <<'PY'
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = pathlib.Path(sys.argv.pop(1))
SELECTOR = ROOT / "scripts" / "select-service-validation.sh"
REGISTRY = ".github/service-release-sources.json"

for tool in ("jq", "git"):
    if shutil.which(tool) is None:
        raise SystemExit(f"{tool} is required to run these tests")


def entry(repository, floor=None, **extra):
    config = {
        "repository": repository,
        "tag_pattern": r"^v[0-9]+\.[0-9]+\.[0-9]+$",
        "poll": True,
        **extra,
    }
    if floor is not None:
        config["release_floor"] = floor
    return config


# Registry order is the order the selector reports services in.
BASE_REGISTRY = {
    "services": {
        "auth": entry("supabase/auth", "v1.0.0"),
        "realtime": entry("supabase/realtime", "v2.0.0"),
        "mailpit": entry(
            "axllent/mailpit",
            external_release_descriptor="services/mailpit/external-release.json",
            poll=False,
        ),
    }
}

AUTH = ["auth\tv1.0.0", "auth\tv1.2.0"]
REALTIME = ["realtime\tv2.0.0", "realtime\tv2.1.0"]
MAILPIT = ["mailpit\tv1.5.0"]


def include(*lines):
    return {
        "include": [
            {"service": service, "version": version}
            for service, version in (line.split("\t") for line in lines)
        ]
    }


class SelectServiceValidationTest(unittest.TestCase):
    def setUp(self):
        self.temporary_directory = tempfile.TemporaryDirectory(prefix="select-validation-test.")
        self.directory = pathlib.Path(self.temporary_directory.name)
        self.addCleanup(self.temporary_directory.cleanup)
        self.repo = self.directory / "repo"
        self.repo.mkdir()
        self.fake_bin = self.directory / "bin"
        self.fake_bin.mkdir()
        self.upstream = self.directory / "upstream"
        self.upstream.mkdir()
        self.trace = self.directory / "gh-trace"
        self.published = self.directory / "published"

        # Fake gh: the poller's release listings come from files; anything
        # other than a releases listing (gh run list, workflow dispatch) is a
        # failure, since selection must be read-only.
        fake_gh = self.fake_bin / "gh"
        fake_gh.write_text(
            "#!/bin/sh\n"
            "set -eu\n"
            "printf '%s\\n' \"$*\" >> \"$FAKE_GH_TRACE\"\n"
            "[ \"$1\" = api ] || { printf 'unexpected gh invocation: %s\\n' \"$*\" >&2; exit 2; }\n"
            "endpoint=''; jq_filter=''; prev=''\n"
            "for arg in \"$@\"; do\n"
            "  case \"$arg\" in repos/*) endpoint=\"$arg\" ;; esac\n"
            "  [ \"$prev\" = --jq ] && jq_filter=\"$arg\"\n"
            "  prev=\"$arg\"\n"
            "done\n"
            "case \"$endpoint\" in\n"
            "  repos/supabase/slim-services/releases*) jq -r \"$jq_filter\" \"$FAKE_PUBLISHED_RELEASES\" ;;\n"
            "  repos/*/releases*) name=${endpoint#repos/}; name=${name%%/releases*}; cat \"$FAKE_UPSTREAM_DIR/$(printf '%s' \"$name\" | tr / _)\" ;;\n"
            "  *) printf 'unexpected gh api endpoint: %s\\n' \"$endpoint\" >&2; exit 2 ;;\n"
            "esac\n",
            encoding="utf-8",
        )
        fake_gh.chmod(0o755)

        # Stub for the Nix derivation comparison (SLIM_NIX_DRV_DIFF). It logs
        # every call, checks BASE_DIR is a checkout of the base revision, and
        # answers from FAKE_DRV_DIFF_RESULTS lines `service[@version] outcome`
        # (outcome: changed, unchanged, failed, none; unlisted is unchanged).
        self.drv_trace = self.directory / "drv-diff-trace"
        self.drv_results = self.directory / "drv-diff-results"
        self.drv_overlap = self.directory / "drv-diff-overlap"
        fake_drv_diff = self.fake_bin / "drv-diff"
        fake_drv_diff.write_text(
            "#!/bin/sh\n"
            "set -eu\n"
            "base_dir=$1; head_dir=$2; service=$3; version=$4\n"
            "printf '%s %s %s\\n' \"$service\" \"$version\" \"$base_dir\" >> \"$FAKE_DRV_DIFF_TRACE\"\n"
            "[ \"$(cat \"$base_dir/flake.nix\")\" = flake ] || { echo 'BASE_DIR is not the base checkout' >&2; exit 2; }\n"
            "[ -f \"$head_dir/scripts/select-service-validation.sh\" ] || { echo 'HEAD_DIR is not the repository root' >&2; exit 2; }\n"
            "mkdir \"$FAKE_DRV_DIFF_LOCK\" 2>/dev/null || touch \"$FAKE_DRV_DIFF_OVERLAP\"\n"
            "sleep 0.2\n"
            "rmdir \"$FAKE_DRV_DIFF_LOCK\" 2>/dev/null || true\n"
            "outcome=$(awk -v pair=\"$service@$version\" -v service=\"$service\" "
            "'$1 == pair { print $2; exit } $1 == service { fallback = $2 } END { if (fallback) print fallback }' "
            "\"$FAKE_DRV_DIFF_RESULTS\" 2>/dev/null | head -n 1)\n"
            "case \"${outcome:-unchanged}\" in\n"
            "  changed) echo changed ;;\n"
            "  unchanged) echo unchanged ;;\n"
            "  failed) echo 'evaluation failed' >&2; exit 1 ;;\n"
            "  none) echo 'no derivation' >&2; exit 3 ;;\n"
            "esac\n",
            encoding="utf-8",
        )
        fake_drv_diff.chmod(0o755)

        self.set_upstream("supabase/auth", ["v1.2.0", "v1.1.0", "v1.0.0"])
        self.set_upstream("supabase/realtime", ["v2.1.0", "v2.0.0"])
        self.published.write_text(
            json.dumps(
                [
                    {"tag_name": tag, "draft": False}
                    for tag in (
                        "auth-v1.1.0-r0",
                        "mailpit-v1.4.0-r0",
                        "mailpit-v1.5.0-r1",
                    )
                ]
            ),
            encoding="utf-8",
        )

        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "Test")
        self.git("config", "commit.gpgsign", "false")
        self.root_commit = self.commit({"README.md": "readme\n"})
        files = {
            "services/auth/build.sh": "auth\n",
            "services/realtime/build.sh": "realtime\n",
            "services/mailpit/external-release.json": "{}\n",
            "services/unknown/build.sh": "unknown\n",
            "sources/auth": "pointer\n",
            "sources/realtime": "pointer\n",
            "scripts/foo.sh": "foo\n",
            "scripts/test-foo.sh": "test\n",
            "scripts/foo.test.ts": "test\n",
            "nix/x.nix": "nix\n",
            "flake.nix": "flake\n",
            "flake.lock": "{}\n",
            ".gitmodules": "modules\n",
            ".dockerignore": "ignore\n",
            ".gitignore": "ignore\n",
            "LICENSE": "license\n",
            "THIRD_PARTY_NOTICES.md": "notices\n",
            "docs/guide.txt": "guide\n",
            ".github/workflows/other.yml": "other\n",
            ".github/workflows/service-release.yml": "release\n",
            ".github/workflows/service-validation.yml": "validation\n",
            ".github/CODEOWNERS": "owners\n",
            REGISTRY: json.dumps(BASE_REGISTRY, indent=2) + "\n",
        }
        self.base = self.commit(files)

    def set_upstream(self, repository, tags):
        (self.upstream / repository.replace("/", "_")).write_text(
            "".join(f"{tag}\n" for tag in tags), encoding="utf-8"
        )

    def git(self, *args):
        return subprocess.run(
            ["git", *args],
            cwd=self.repo,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.strip()

    def commit(self, files):
        for name, content in files.items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            if content is None:
                path.unlink()
            else:
                path.write_text(content, encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "change")
        return self.git("rev-parse", "HEAD")

    def head_with(self, files):
        # Every case branches from the same base commit.
        self.git("reset", "-q", "--hard", self.base)
        return self.commit(files)

    def registry_with(self, mutate):
        registry = json.loads(json.dumps(BASE_REGISTRY))
        mutate(registry)
        return {REGISTRY: json.dumps(registry, indent=2) + "\n"}

    def select(self, base, head, *flags, **extra_environment):
        environment = {
            **os.environ,
            "PATH": f"{self.fake_bin}:{os.environ['PATH']}",
            "GH_TOKEN": "test-token",
            "SERVICE_RELEASE_CONFIG": str(self.repo / REGISTRY),
            "FAKE_GH_TRACE": str(self.trace),
            "FAKE_PUBLISHED_RELEASES": str(self.published),
            "FAKE_UPSTREAM_DIR": str(self.upstream),
            "SLIM_NIX_DRV_DIFF": str(self.fake_bin / "drv-diff"),
            "FAKE_DRV_DIFF_TRACE": str(self.drv_trace),
            "FAKE_DRV_DIFF_RESULTS": str(self.drv_results),
            "FAKE_DRV_DIFF_LOCK": str(self.directory / "drv-diff-lock"),
            "FAKE_DRV_DIFF_OVERLAP": str(self.drv_overlap),
            **extra_environment,
        }
        return subprocess.run(
            [str(SELECTOR), *flags, base, head],
            cwd=self.repo,
            text=True,
            capture_output=True,
            env=environment,
            check=False,
        )

    def rebase(self, mutate_registry, files=None):
        """Make a new base commit with a different registry for later cases."""
        registry = json.loads(json.dumps(BASE_REGISTRY))
        mutate_registry(registry)
        self.git("reset", "-q", "--hard", self.base)
        self.base = self.commit(
            {REGISTRY: json.dumps(registry, indent=2) + "\n", **(files or {})}
        )

    def drv_results_are(self, *lines):
        self.drv_results.write_text("".join(f"{line}\n" for line in lines), encoding="utf-8")

    def drv_calls(self):
        if not self.drv_trace.exists():
            return []
        return [
            tuple(line.split(" ")[:2])
            for line in self.drv_trace.read_text(encoding="utf-8").splitlines()
        ]

    def assert_selection(self, files, expected_lines, base=None, **extra_environment):
        for leftover in (self.trace, self.drv_trace):
            if leftover.exists():
                leftover.unlink()
        head = self.head_with(files)
        result = self.select(base or self.base, head, **extra_environment)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), include(*expected_lines))
        # Compact single-line JSON, ready for a workflow matrix.
        self.assertEqual(
            result.stdout.strip(),
            json.dumps(include(*expected_lines), separators=(",", ":")),
        )
        self.assertIn("selected pairs:", result.stderr)
        return result

    def assert_nothing_selected(self, files):
        result = self.assert_selection(files, [])
        self.assertFalse(self.trace.exists(), "the poller must not run")
        self.assertEqual(self.drv_calls(), [], "no derivation may be compared")
        self.assertIn("selected services: none", result.stderr)
        return result

    def test_ignored_paths_select_nothing_and_skip_the_poller(self):
        result = self.assert_nothing_selected(
            {
                "README.md": "changed\n",
                "docs/guide.txt": "changed\n",
                "docs/nested/more.html": "new\n",
                "services/auth/NOTES.md": "notes\n",
                ".gitignore": "changed\n",
                ".gitattributes": "changed\n",
                "scripts/test-foo.sh": "changed\n",
                "scripts/foo.test.ts": "changed\n",
                ".github/workflows/other.yml": "changed\n",
                ".github/CODEOWNERS": "changed\n",
            }
        )
        self.assertIn("README.md -> ignored", result.stderr)
        self.assertIn(".github/workflows/other.yml -> ignored", result.stderr)

    def test_no_changes_select_nothing(self):
        head = self.head_with({})
        result = self.select(self.base, head)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), {"include": []})
        self.assertFalse(self.trace.exists())

    def test_service_directory_selects_that_service(self):
        result = self.assert_selection({"services/realtime/build.sh": "changed\n"}, REALTIME)
        self.assertIn("services/realtime/build.sh -> realtime", result.stderr)

    def test_selected_services_follow_registry_order_with_floor_and_newest(self):
        self.assert_selection(
            {
                "services/mailpit/new.txt": "x\n",
                "services/auth/build.sh": "changed\n",
                "services/auth/lib.sh": "new\n",
            },
            AUTH + MAILPIT,
        )

    def test_unregistered_service_directory_is_ignored_with_a_notice(self):
        result = self.assert_nothing_selected({"services/unknown/build.sh": "changed\n"})
        self.assertIn("not a registered service", result.stderr)

    def test_source_pointer_selects_its_service_or_everything_when_unknown(self):
        self.assert_selection({"sources/auth": "bumped\n"}, AUTH)
        self.assert_selection(
            {"sources/mystery": "pointer\n"}, AUTH + REALTIME + MAILPIT
        )

    def test_registry_change_selects_only_services_whose_entry_changed(self):
        def raise_realtime_floor(registry):
            registry["services"]["realtime"]["release_floor"] = "v2.1.0"

        self.assert_selection(self.registry_with(raise_realtime_floor), ["realtime\tv2.1.0"])

        def add_service(registry):
            registry["services"]["pgmeta"] = entry("supabase/pgmeta", "v0.1.0")

        self.set_upstream("supabase/pgmeta", ["v0.2.0", "v0.1.0"])
        self.assert_selection(
            self.registry_with(add_service),
            ["pgmeta\tv0.1.0", "pgmeta\tv0.2.0"],
        )

        def remove_service(registry):
            del registry["services"]["mailpit"]

        # A removed service is not validated: nothing remains to build.
        self.assert_nothing_selected(self.registry_with(remove_service))

    def test_registry_formatting_only_change_selects_nothing(self):
        self.assert_nothing_selected(
            {REGISTRY: json.dumps(BASE_REGISTRY, separators=(",", ":")) + "\n"}
        )

    def test_registry_change_outside_services_selects_everything(self):
        def add_top_level_key(registry):
            registry["schema"] = 2

        self.assert_selection(
            self.registry_with(add_top_level_key), AUTH + REALTIME + MAILPIT
        )

    def test_registry_missing_at_base_selects_every_service(self):
        # root_commit predates the registry file.
        head = self.head_with({})
        result = self.select(self.root_commit, head)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            json.loads(result.stdout), include(*(AUTH + REALTIME + MAILPIT))
        )

    def with_canary_members(self):
        """Registry holding two canary members next to auth, realtime, mailpit."""

        def add_members(registry):
            registry["services"]["postgrest"] = entry(
                "PostgREST/postgrest", "v13.0", tag_pattern=r"^v[0-9]+\.[0-9]+$"
            )
            registry["services"]["vector"] = entry(
                "vectordotdev/vector",
                external_release_descriptor="services/vector/external-release.json",
                artifact_source="upstream-archive",
                image_release="mirror",
                tag_pattern=r"^[0-9]+\.[0-9]+\.[0-9]+$",
                poll=False,
            )

        self.rebase(add_members)
        self.set_upstream("PostgREST/postgrest", ["v14.2", "v14.1", "v13.0"])
        self.published.write_text(
            json.dumps(
                [
                    {"tag_name": tag, "draft": False}
                    for tag in (
                        "mailpit-v1.4.0-r0",
                        "mailpit-v1.5.0-r1",
                        "vector-0.4.0-r0",
                        "vector-0.5.0-r1",
                    )
                ]
            ),
            encoding="utf-8",
        )

    POSTGREST = ["postgrest\tv13.0", "postgrest\tv14.2"]
    VECTOR = ["vector\t0.5.0"]

    def test_release_plumbing_validates_the_canary_set_at_its_newest_version(self):
        self.with_canary_members()
        for path in (
            ".github/workflows/service-release.yml",
            ".github/workflows/service-validation.yml",
            "scripts/plan-release-revision.sh",
        ):
            with self.subTest(path=path):
                result = self.assert_selection(
                    {path: "changed\n"}, ["postgrest\tv14.2", "vector\t0.5.0"]
                )
                self.assertIn(f"{path} -> canary services", result.stderr)
                self.assertIn("postgrest@v14.2: canary for", result.stderr)

    def test_release_plumbing_selects_everything_when_no_canary_service_is_registered(self):
        result = self.assert_selection(
            {".github/workflows/service-release.yml": "changed\n"},
            AUTH + REALTIME + MAILPIT,
        )
        self.assertIn("no canary service is in the registry", result.stderr)

    def test_canary_adds_to_a_service_selection_without_duplicates(self):
        self.with_canary_members()
        self.assert_selection(
            {
                ".github/workflows/service-release.yml": "changed\n",
                "services/postgrest/build.sh": "changed\n",
                "services/auth/build.sh": "changed\n",
            },
            AUTH + self.POSTGREST + self.VECTOR,
        )

    def test_publish_only_and_selection_tooling_paths_are_ignored(self):
        self.assert_nothing_selected(
            {
                "scripts/assert-revision-unpublished.sh": "changed\n",
                "scripts/select-service-validation.sh": "changed\n",
                "scripts/nix-drv-diff.sh": "changed\n",
            }
        )

    def test_nix_inputs_select_the_pairs_whose_derivations_changed(self):
        self.drv_results_are(
            "auth changed",
            "realtime@v2.1.0 changed",
            "mailpit none",
        )
        for path in ("nix/x.nix", "flake.nix", "flake.lock"):
            with self.subTest(path=path):
                result = self.assert_selection(
                    {path: "changed\n"}, AUTH + ["realtime\tv2.1.0"]
                )
                self.assertIn(f"{path} -> Nix derivation diff", result.stderr)
                self.assertIn("auth@v1.2.0: Nix derivation changed: " + path, result.stderr)
                self.assertIn("realtime@v2.0.0: Nix derivations unchanged", result.stderr)
                self.assertIn("mailpit@v1.5.0: no Nix derivation", result.stderr)
                self.assertCountEqual(
                    self.drv_calls(),
                    [
                        ("auth", "v1.0.0"),
                        ("auth", "v1.2.0"),
                        ("realtime", "v2.0.0"),
                        ("realtime", "v2.1.0"),
                        ("mailpit", "v1.5.0"),
                    ],
                )

    def test_a_failed_derivation_comparison_selects_the_pair(self):
        self.drv_results_are("auth unchanged", "realtime failed", "mailpit none")
        result = self.assert_selection({"nix/x.nix": "changed\n"}, REALTIME)
        self.assertIn("realtime@v2.0.0: derivation comparison failed (exit 1)", result.stderr)
        self.assertIn("[realtime@v2.1.0] evaluation failed", result.stderr)

    def test_nix_inputs_with_every_derivation_unchanged_select_nothing(self):
        result = self.assert_selection({"nix/x.nix": "changed\n"}, [])
        self.assertIn("selected pairs: none", result.stderr)
        self.assertEqual(len(self.drv_calls()), 5)

    def test_a_service_without_a_derivation_is_dropped_after_its_first_pair(self):
        self.drv_results_are("auth none")
        self.assert_selection(
            {"nix/x.nix": "changed\n"}, [], SLIM_NIX_DRV_DIFF_JOBS="1"
        )
        self.assertEqual(
            [call for call in self.drv_calls() if call[0] == "auth"], [("auth", "v1.0.0")]
        )

    def test_pairs_selected_by_another_rule_skip_the_derivation_comparison(self):
        self.drv_results_are("auth changed", "realtime changed", "mailpit unchanged")
        self.assert_selection(
            {"services/auth/build.sh": "changed\n", "nix/x.nix": "changed\n"},
            AUTH + REALTIME,
        )
        self.assertNotIn("auth", {service for service, _ in self.drv_calls()})
        self.assertEqual(
            {service for service, _ in self.drv_calls()}, {"realtime", "mailpit"}
        )

    def test_derivation_comparison_runs_against_a_base_checkout_that_is_removed(self):
        self.drv_results_are("auth changed")
        self.assert_selection({"nix/x.nix": "changed\n"}, AUTH)
        base_dirs = {
            line.split(" ")[2]
            for line in self.drv_trace.read_text(encoding="utf-8").splitlines()
        }
        self.assertEqual(len(base_dirs), 1)
        self.assertFalse(pathlib.Path(base_dirs.pop()).exists())
        self.assertEqual(len(self.git("worktree", "list").splitlines()), 1)

    def test_derivation_comparison_parallelism_is_bounded_by_the_jobs_variable(self):
        self.assert_selection(
            {"nix/x.nix": "changed\n"}, [], SLIM_NIX_DRV_DIFF_JOBS="1"
        )
        self.assertFalse(self.drv_overlap.exists(), "comparisons overlapped with one job")

    def test_a_script_a_recipe_variable_names_selects_that_service_fully(self):
        self.with_canary_members()
        result = self.assert_selection(
            {"nix/portable-postgrest/postgrest-linux-fixup.sh": "changed\n"},
            self.POSTGREST,
        )
        self.assertIn("services whose recipe runs it: postgrest (ARTIFACT_POSTPROCESS_SCRIPT)", result.stderr)
        self.assertIn("recipe ARTIFACT_POSTPROCESS_SCRIPT runs nix/portable-postgrest/postgrest-linux-fixup.sh", result.stderr)
        self.assertNotIn("postgrest", {service for service, _ in self.drv_calls()})
        self.assertIn("vector", {service for service, _ in self.drv_calls()})

    def test_a_recipe_script_applies_to_any_path_not_only_nix_inputs(self):
        # imgproxy's recipe names services/imgproxy/smoke.sh and
        # services/imgproxy/external-source-lock.sh; with imgproxy registered
        # they select it fully, though neither is a Nix input.
        def add_imgproxy(registry):
            registry["services"]["imgproxy"] = entry(
                "imgproxy/imgproxy",
                external_release_descriptor="services/imgproxy/external-release.json",
                artifact_source="external-source",
                image_release="mirror",
                tag_pattern=r"^v[0-9]+\.[0-9]+\.[0-9]+$",
                poll=False,
            )

        self.rebase(add_imgproxy)
        self.published.write_text(
            json.dumps(
                [
                    {"tag_name": tag, "draft": False}
                    for tag in ("mailpit-v1.4.0-r0", "mailpit-v1.5.0-r1", "imgproxy-v3.0.0-r0")
                ]
            ),
            encoding="utf-8",
        )
        for path, variable in (
            ("services/imgproxy/smoke.sh", "MIRROR_SMOKE_SCRIPT"),
            ("services/imgproxy/external-source-lock.sh", "EXTERNAL_SOURCE_LOCK_SCRIPT"),
        ):
            with self.subTest(path=path):
                result = self.assert_selection({path: "changed\n"}, ["imgproxy\tv3.0.0"])
                self.assertIn(f"recipe {variable} runs {path}", result.stderr)

    def test_a_path_only_a_recipe_comment_mentions_selects_nothing_by_that_rule(self):
        # postgrest/recipe.env mentions nix/packages/postgrest.nix in a comment
        # only: it is a Nix input (diff), not a script the recipe runs.
        self.with_canary_members()
        self.drv_results_are("auth unchanged", "realtime unchanged", "mailpit none", "vector none")
        result = self.assert_selection({"nix/packages/postgrest.nix": "changed\n"}, [])
        mapping = [l for l in result.stderr.splitlines() if l.startswith("nix/packages/postgrest.nix ->")]
        self.assertNotIn("recipe", mapping[0])
        self.assertIn("postgrest", {service for service, _ in self.drv_calls()})

    def test_license_files_are_nix_inputs_and_image_backend_inputs(self):
        self.with_canary_members()
        self.drv_results_are("auth unchanged", "realtime unchanged", "mailpit none", "vector none")
        for path in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
            with self.subTest(path=path):
                result = self.assert_selection({path: "changed\n"}, self.POSTGREST)
                self.assertIn(f"{path} -> services with ARTIFACT_BACKEND=image", result.stderr)
                self.assertIn("Nix derivation diff", result.stderr)
                self.assertNotIn("postgrest", {service for service, _ in self.drv_calls()})
                self.assertIn("auth", {service for service, _ in self.drv_calls()})

    def test_needs_nix_reports_whether_a_nix_input_changed(self):
        for files, expected in (
            ({"nix/x.nix": "changed\n"}, "true"),
            ({"flake.lock": "changed\n"}, "true"),
            ({"services/auth/build.sh": "changed\n", "scripts/lib.sh": "x\n"}, "false"),
            ({"README.md": "changed\n"}, "false"),
        ):
            with self.subTest(files=sorted(files)):
                head = self.head_with(files)
                result = self.select(self.base, head, "--needs-nix")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), expected)
                self.assertFalse(self.trace.exists(), "the poller must not run")

    def test_backend_scripts_select_the_services_whose_recipe_uses_them(self):
        for path, expected in (
            ("scripts/build-artifact-from-upstream.sh", MAILPIT),
            ("scripts/extract-upstream-archive.py", MAILPIT),
            ("scripts/mirror-upstream-image.sh", MAILPIT),
            ("scripts/build-artifact-from-nix.sh", AUTH + REALTIME),
            ("scripts/prepare-nix-release.sh", AUTH + REALTIME),
            ("scripts/plan-external-release.sh", MAILPIT),
        ):
            with self.subTest(path=path):
                result = self.assert_selection({path: "changed\n"}, expected)
                self.assertEqual(self.drv_calls(), [])
                self.assertIn(f"{path} -> services with", result.stderr)

    def test_backend_scripts_select_nothing_when_no_registered_service_uses_them(self):
        for path in (
            "scripts/build-artifact-from-image.sh",
            "scripts/identity-lib.sh",
            "scripts/introspect-upstream-identity.sh",
            "scripts/resolve-dockerhub-release.sh",
        ):
            with self.subTest(path=path):
                result = self.assert_nothing_selected({path: "changed\n"})
                self.assertIn("none registered", result.stderr)

    def test_backend_is_read_for_every_target_os(self):
        # PostgREST builds from an image on linux and with Nix on darwin.
        self.with_canary_members()
        self.assert_selection(
            {"scripts/build-artifact-from-image.sh": "changed\n"}, self.POSTGREST
        )
        self.assert_selection(
            {"scripts/build-artifact-from-nix.sh": "changed\n"},
            AUTH + REALTIME + self.POSTGREST,
        )

    def test_a_script_that_is_both_a_backend_script_and_a_nix_input_does_both(self):
        self.with_canary_members()
        self.drv_results_are("auth changed", "realtime changed", "mailpit none", "vector none")
        self.assert_selection(
            {"scripts/prune-runtime-tree.sh": "changed\n"},
            AUTH + REALTIME + self.POSTGREST,
        )
        self.assertNotIn("postgrest", {service for service, _ in self.drv_calls()})

    def test_a_recipe_that_cannot_be_loaded_selects_every_service(self):
        def add_unknown_service(registry):
            registry["services"]["ghost"] = entry("example/ghost", "v1.0.0")

        self.rebase(add_unknown_service)
        self.set_upstream("example/ghost", ["v1.1.0", "v1.0.0"])
        result = self.assert_selection(
            {"scripts/build-artifact-from-nix.sh": "changed\n"},
            AUTH + REALTIME + MAILPIT + ["ghost\tv1.0.0", "ghost\tv1.1.0"],
        )
        self.assertIn("could not classify", result.stderr)

    def test_scripts_every_build_uses_select_every_service(self):
        everything = AUTH + REALTIME + MAILPIT
        for path in (
            "scripts/lib.sh",
            "scripts/smoke.sh",
            "scripts/ci-build-service.sh",
            "scripts/nix.sh",
            "scripts/validate-artifact-symlinks.py",
        ):
            with self.subTest(path=path):
                self.assert_selection({path: "changed\n"}, everything)
                self.assertEqual(self.drv_calls(), [])

    def test_shared_and_unclassified_paths_select_every_service(self):
        everything = AUTH + REALTIME + MAILPIT
        for path in (
            "scripts/foo.sh",
            "scripts/new-helper.sh",
            ".gitmodules",
            ".dockerignore",
            ".bun-version",
            "weird/unclassified.txt",
        ):
            with self.subTest(path=path):
                result = self.assert_selection({path: "changed\n"}, everything)
                self.assertIn(f"{path} -> all services", result.stderr)

    def test_ignored_paths_do_not_narrow_a_service_selection(self):
        self.assert_selection(
            {
                "README.md": "changed\n",
                "scripts/test-foo.sh": "changed\n",
                "services/auth/build.sh": "changed\n",
            },
            AUTH,
        )

    def test_poller_failure_fails_the_selection(self):
        (self.upstream / "supabase_auth").unlink()
        head = self.head_with({"services/auth/build.sh": "changed\n"})
        result = self.select(self.base, head)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")

    def test_poller_is_read_only(self):
        self.assert_selection({"services/auth/build.sh": "changed\n"}, AUTH)
        calls = self.trace.read_text(encoding="utf-8").splitlines()
        self.assertTrue(calls)
        self.assertTrue(all(call.startswith("api ") for call in calls), calls)

    def test_usage_error_without_revisions(self):
        result = subprocess.run(
            [str(SELECTOR)], cwd=self.repo, text=True, capture_output=True, check=False
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("usage:", result.stderr)


if __name__ == "__main__":
    unittest.main()
PY
