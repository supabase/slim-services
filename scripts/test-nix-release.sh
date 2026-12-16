#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "$ROOT_DIR" <<'PY'
import json
import os
import pathlib
import io
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest

ROOT = pathlib.Path(sys.argv[1])
sys.argv[1:] = []

class NativeReleaseTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="slim-nix-release-test.")
        self.addCleanup(self.tmp.cleanup)
        self.repo = pathlib.Path(self.tmp.name) / "repo"
        self.repo.mkdir()
        (self.repo / "scripts").symlink_to(ROOT / "scripts")
        for name in ("LICENSE", "THIRD_PARTY_NOTICES.md"):
            (self.repo / name).symlink_to(ROOT / name)
        service = self.repo / "services/auth"
        service.mkdir(parents=True)
        (service / "recipe.env").write_text('SOURCE_DIR="sources/auth"\nSOURCE_REF="${SOURCE_REF:-v1.0.0}"\nARTIFACT_BACKEND="nix"\nPORTABLE="true"\nENTRYPOINT_JSON=\'[]\'\nCMD_JSON=\'["auth"]\'\n')
        self.source = self.repo / "sources/auth"
        self.source.mkdir(parents=True)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.test")
        self.commit("v1.0.0")
        self.runtime = self.repo / "runtime"
        (self.runtime / "bin").mkdir(parents=True)
        (self.runtime / "bin/auth").write_text("#!/bin/sh\necho fixture\n")
        (self.runtime / "bin/auth").chmod(0o755)
        self.fakebin = self.repo / "fakebin"
        self.fakebin.mkdir()
        nix = self.fakebin / "nix"
        nix.write_text("#!" + sys.executable + "\n" + '''import json, os, pathlib, sys
args = sys.argv[1:]
release_dir = args[args.index("--override-input") + 2].removeprefix("path:")
release = json.loads((pathlib.Path(release_dir) / "release.json").read_text())
installable = next(a for a in args if "#" in a)
with open(os.environ["NIX_TRACE"], "a") as trace:
    trace.write(json.dumps({"args": args, "release": release}) + "\\n")
if "eval" in args:
    if installable.endswith("pinnedProbes"):
        print(os.environ.get("FAKE_PINNED_PROBES", '{"vendor_hash": "https://example.test/vendor-current.tar.gz"}'))
    else:
        print('["vendor_hash"]')
elif "dependencyProbes" in installable:
    if os.environ.get("PROBE_BROKEN"):
        print("source dependency fetch failed", file=sys.stderr)
    else:
        print("hash mismatch: got: sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", file=sys.stderr)
    sys.exit(1)
else:
    assert "vendor_hash" in release["hashes"]
    assert (pathlib.Path(release_dir) / "source/version.txt").read_text() == release["version"]
    if os.environ.get("FAKE_HASH_MISMATCH"):
        pinned = release["hashes"]["vendor_hash"]
        print("error: hash mismatch in fixed-output derivation '/nix/store/xxx-auth-vendor.drv':", file=sys.stderr)
        print("         specified: " + pinned, file=sys.stderr)
        print("            got:    sha256-0000000000000000000000000000000000000000000=", file=sys.stderr)
        sys.exit(1)
    print(os.environ["NIX_RUNTIME"])
''')
        nix.chmod(0o755)
        self.trace = self.repo / "trace.jsonl"
        self.env = dict(os.environ, PATH=f"{self.fakebin}:{os.environ['PATH']}",
                        NIX_TRACE=str(self.trace), NIX_RUNTIME=str(self.runtime),
                        TARGET_OS="linux", ARCH="amd64", ARTIFACT_ARCHIVE_ON_BUILD="0")

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.source), *args], text=True).strip()

    def commit(self, version):
        (self.source / "version.txt").write_text(version)
        self.git("add", "version.txt")
        self.git("commit", "-qm", version)
        self.git("tag", version)
        return self.git("rev-parse", "HEAD")

    def build(self, version="v1.0.0", **env):
        return subprocess.run(["bash", str(self.repo / "scripts/build-artifact.sh"), "auth", version],
                              env=dict(self.env, SOURCE_REF=version, **env), text=True, capture_output=True)

    # Stubs the published-revision lookup the pin seeding step performs via
    # `gh`, the way the fake `nix` above stubs Nix: one `gh api --paginate`
    # call lists release tags, one `gh api .../releases/tags/<tag>` call
    # lists that release's asset names, and `gh release download` places
    # the matched manifest asset. Each of the three can be made to fail
    # independently to exercise the fail-closed paths. Returns the env
    # overrides the test should pass to self.build() to use this fake.
    def write_fake_gh(self, tags, manifest_tag=None, manifest_data=None, asset_name=None,
                       list_fails=False, assets_fail=False, download_fails=False):
        gh = self.fakebin / "gh"
        gh.write_text("#!" + sys.executable + "\n" + '''import json, os, pathlib, shutil, sys
args = sys.argv[1:]
trace_path = os.environ.get("GH_TRACE")
if trace_path:
    with open(trace_path, "a") as trace:
        trace.write(json.dumps(args) + "\\n")
if args[:2] == ["api", "--paginate"]:
    if os.environ.get("FAKE_GH_LIST_FAILS"):
        print("gh: release listing failed", file=sys.stderr)
        sys.exit(1)
    for tag in json.loads(os.environ.get("FAKE_RELEASE_TAGS", "[]")):
        print(tag)
    sys.exit(0)
if args[:1] == ["api"] and len(args) > 1 and "/releases/tags/" in args[1]:
    if os.environ.get("FAKE_GH_ASSETS_FAILS"):
        print("gh: could not list release assets", file=sys.stderr)
        sys.exit(1)
    tag = args[1].rsplit("/releases/tags/", 1)[1]
    expected_tag = os.environ.get("FAKE_RELEASE_TAG_WITH_MANIFEST", "")
    asset = os.environ.get("FAKE_RELEASE_ASSET_NAME", "")
    if asset and tag == expected_tag:
        print(asset)
    sys.exit(0)
if args[:2] == ["release", "download"]:
    if os.environ.get("FAKE_GH_DOWNLOAD_FAILS"):
        print("gh: download failed", file=sys.stderr)
        sys.exit(1)
    tag = args[2]
    expected_tag = os.environ.get("FAKE_RELEASE_TAG_WITH_MANIFEST", "")
    manifest_src = os.environ.get("FAKE_RELEASE_MANIFEST", "")
    asset = os.environ.get("FAKE_RELEASE_ASSET_NAME", "")
    dest = args[args.index("--dir") + 1] if "--dir" in args else None
    if tag == expected_tag and manifest_src and dest:
        pathlib.Path(dest).mkdir(parents=True, exist_ok=True)
        shutil.copy(manifest_src, os.path.join(dest, asset))
        sys.exit(0)
    print("release asset not found: " + tag, file=sys.stderr)
    sys.exit(1)
print("unexpected gh invocation: " + " ".join(args), file=sys.stderr)
sys.exit(1)
''')
        gh.chmod(0o755)
        self.gh_trace = self.repo / "gh-trace.jsonl"
        env = {
            "GH_REPO": "supabase/slim-services",
            "GH_TOKEN": "test-token",
            "GH_TRACE": str(self.gh_trace),
            "FAKE_RELEASE_TAGS": json.dumps(tags),
        }
        if list_fails:
            env["FAKE_GH_LIST_FAILS"] = "1"
        if assets_fail:
            env["FAKE_GH_ASSETS_FAILS"] = "1"
        if download_fails:
            env["FAKE_GH_DOWNLOAD_FAILS"] = "1"
        if manifest_tag:
            manifest_path = self.repo / "fixture-manifest.json"
            manifest_path.write_text(json.dumps(manifest_data))
            env["FAKE_RELEASE_TAG_WITH_MANIFEST"] = manifest_tag
            env["FAKE_RELEASE_MANIFEST"] = str(manifest_path)
            env["FAKE_RELEASE_ASSET_NAME"] = asset_name or f"{manifest_tag}-linux-amd64.manifest.json"
        return env

    def test_new_version_resolves_hashes_and_builds_without_a_repository_lock_update(self):
        for version in ("v1.0.0", "v1.1.0"):
            if version == "v1.1.0":
                self.commit(version)
            result = self.build(version)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            artifact = self.repo / "artifacts/auth" / version / "linux-amd64"
            manifest = json.loads((artifact / "manifest.json").read_text())
            self.assertEqual(manifest["source_commit"], self.git("rev-parse", "HEAD"))
            self.assertEqual(manifest["nix_release"]["version"], version)
            self.assertEqual(manifest["version"], f"{version}-r0")
            self.assertEqual(manifest["upstream_version"], version)
            self.assertEqual(manifest["revision"], 0)
            self.assertIn("vendor_hash", manifest["nix_derived_hashes"])
            self.assertIsNone(manifest["archive"])
            self.assertEqual((artifact / "rootfs/bin/auth").read_bytes(), (self.runtime / "bin/auth").read_bytes())
        calls = [json.loads(line) for line in self.trace.read_text().splitlines()]
        # Per build: eval pinnedProbes, eval probeOrder, probe vendor_hash,
        # build runtime.
        self.assertEqual(len(calls), 8)
        self.assertTrue(all("--impure" not in call["args"] for call in calls))
        self.assertTrue(all("--no-write-lock-file" in call["args"] for call in calls))

    def test_real_probe_failure_stops_before_the_runtime_build(self):
        result = self.build(PROBE_BROKEN="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Nix failed without resolving", result.stderr)
        self.assertFalse((self.repo / "artifacts/auth/v1.0.0/linux-amd64/rootfs").exists())

    def test_dirty_source_is_rejected_before_nix_runs(self):
        (self.source / "version.txt").write_text("modified")
        result = self.build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("local modifications", result.stderr)
        self.assertFalse(self.trace.exists())

    def test_wrong_source_commit_is_rejected_before_nix_runs(self):
        self.commit("v1.1.0")
        result = self.build("v1.0.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("expected v1.0.0", result.stderr)
        self.assertFalse(self.trace.exists())

    def test_postgres_hub_tag_selects_postgres_major(self):
        service = self.repo / "services/postgres"
        service.mkdir(parents=True)
        (service / "recipe.env").write_text(
            'SOURCE_DIR="sources/postgres"\n'
            'SOURCE_REF="${SOURCE_REF:-17.6.1.159}"\n'
            'ARTIFACT_BACKEND="nix"\n'
            'PORTABLE="true"\n'
            "ENTRYPOINT_JSON='[]'\n"
            "CMD_JSON='[\"postgres\"]'\n",
            encoding="utf-8",
        )
        source = self.repo / "sources/postgres"
        source.mkdir()
        git = ["git", "-C", str(source)]
        subprocess.check_call([*git, "init", "-q"])
        subprocess.check_call([*git, "config", "user.name", "Fixture"])
        subprocess.check_call([*git, "config", "user.email", "fixture@example.test"])
        for version, major in (
            ("15.14.1.159", "15"),
            ("17.6.1.159", "17"),
            ("17.9.0.028-orioledb", "orioledb-17"),
        ):
            (source / "version.txt").write_text(version, encoding="utf-8")
            subprocess.check_call([*git, "add", "version.txt"])
            subprocess.check_call([*git, "commit", "-qm", version])
            subprocess.check_call([*git, "tag", "-f", version])
            result = subprocess.run(
                ["bash", str(self.repo / "scripts/build-artifact.sh"), "postgres", version],
                env=dict(self.env, SOURCE_REF=version),
                text=True,
                capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        calls = [json.loads(line) for line in self.trace.read_text().splitlines() if line.strip()]
        majors = []
        for call in calls:
            installable = next(arg for arg in call["args"] if "#" in arg)
            if ".runtime" in installable:
                majors.append(call["release"]["postgresMajor"])
        self.assertEqual(majors, ["15", "17", "orioledb-17"])

    # Default FAKE_PINNED_PROBES URL set by the fake nix above.
    PIN_URL = "https://example.test/vendor-current.tar.gz"

    def test_published_revision_pins_by_key_when_manifest_predates_url_recording(self):
        pinned_hash = "sha256-PinnedPinnedPinnedPinnedPinnedPinnedPinnedAA="
        manifest = {
            "service": "auth", "version": "v1.0.0-r0", "platform": "linux/amd64",
            "nix_derived_hashes": {"vendor_hash": pinned_hash},
        }
        gh_env = self.write_fake_gh(["auth-v1.0.0-r0"], manifest_tag="auth-v1.0.0-r0", manifest_data=manifest)
        result = self.build("v1.0.0", **gh_env)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn("pinning vendor_hash", result.stdout)
        self.assertIn("URL unrecorded", result.stdout)
        manifest_out = json.loads((self.repo / "artifacts/auth/v1.0.0/linux-amd64/manifest.json").read_text())
        self.assertEqual(manifest_out["nix_derived_hashes"]["vendor_hash"], pinned_hash)
        self.assertEqual(manifest_out["nix_pinned_urls"]["vendor_hash"], self.PIN_URL)
        # The only pinned key (vendor_hash) is seeded from the published
        # manifest, so the probe loop never calls dependencyProbes for it.
        calls = [json.loads(line) for line in self.trace.read_text().splitlines()]
        self.assertFalse(any("dependencyProbes" in " ".join(call["args"]) for call in calls))

    def test_pinned_hash_mismatch_fails_the_build_with_a_clear_error_and_does_not_reprobe(self):
        pinned_hash = "sha256-PinnedPinnedPinnedPinnedPinnedPinnedPinnedAA="
        manifest = {
            "service": "auth", "version": "v1.0.0-r0", "platform": "linux/amd64",
            "nix_derived_hashes": {"vendor_hash": pinned_hash},
        }
        gh_env = self.write_fake_gh(["auth-v1.0.0-r0"], manifest_tag="auth-v1.0.0-r0", manifest_data=manifest)
        result = self.build("v1.0.0", FAKE_HASH_MISMATCH="1", **gh_env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("[slim] ERROR:", result.stderr)
        self.assertIn("vendor_hash", result.stderr)
        self.assertIn(pinned_hash, result.stderr)
        self.assertIn("auth-v1.0.0-r0", result.stderr)
        self.assertIn(self.PIN_URL, result.stderr)
        self.assertIn("upstream artifact changed", result.stderr)
        self.assertFalse((self.repo / "artifacts/auth/v1.0.0/linux-amd64/rootfs").exists())
        # No fallback re-probe of the pinned key after the mismatch.
        calls = [json.loads(line) for line in self.trace.read_text().splitlines()]
        self.assertFalse(any("dependencyProbes" in " ".join(call["args"]) for call in calls))

    def test_no_published_revision_behaves_unchanged(self):
        gh_env = self.write_fake_gh([])
        result = self.build("v1.0.0", **gh_env)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertNotIn("pinning vendor_hash", result.stdout)
        calls = [json.loads(line) for line in self.trace.read_text().splitlines()]
        self.assertTrue(any("dependencyProbes" in " ".join(call["args"]) for call in calls))

    def test_published_release_url_mismatch_skips_pin_and_probes_normally(self):
        pinned_hash = "sha256-PinnedPinnedPinnedPinnedPinnedPinnedPinnedAA="
        manifest = {
            "service": "auth", "version": "v1.0.0-r0", "platform": "linux/amd64",
            "nix_derived_hashes": {"vendor_hash": pinned_hash},
            "nix_pinned_urls": {"vendor_hash": "https://example.test/vendor-OLD.tar.gz"},
        }
        gh_env = self.write_fake_gh(["auth-v1.0.0-r0"], manifest_tag="auth-v1.0.0-r0", manifest_data=manifest)
        result = self.build("v1.0.0", **gh_env)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn("URL changed", result.stdout)
        self.assertNotIn("pinning vendor_hash", result.stdout)
        # Not pinned (the recipe moved vendor_hash to a different URL since
        # that release): the probe loop still resolves it itself.
        calls = [json.loads(line) for line in self.trace.read_text().splitlines()]
        self.assertTrue(any("dependencyProbes" in " ".join(call["args"]) for call in calls))

    # Fixture hashes are well-formed SRI values (43 base64 chars + "=").
    OLD_HASH = "sha256-" + "O" * 43 + "="
    NEW_HASH = "sha256-" + "N" * 43 + "="

    def write_replacements(self, entries):
        (self.repo / "services/auth/upstream-replacements.json").write_text(
            entries if isinstance(entries, str) else json.dumps(entries))

    def replacement_entry(self, **overrides):
        return {"url": self.PIN_URL, "replaced": self.OLD_HASH, "replacement": self.NEW_HASH,
                "reason": "Upstream re-uploaded the asset to fix a defect.", **overrides}

    def publish_old_hash(self):
        manifest = {
            "service": "auth", "version": "v1.0.0-r0", "platform": "linux/amd64",
            "nix_derived_hashes": {"vendor_hash": self.OLD_HASH},
        }
        return self.write_fake_gh(["auth-v1.0.0-r0"], manifest_tag="auth-v1.0.0-r0", manifest_data=manifest)

    def nix_calls(self):
        return [json.loads(line) for line in self.trace.read_text().splitlines()]

    def test_matching_upstream_replacement_pins_the_replacement_hash(self):
        self.write_replacements([self.replacement_entry()])
        result = self.build("v1.0.0", **self.publish_old_hash())
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertIn("pinning vendor_hash to the reviewed upstream replacement of auth-v1.0.0-r0", result.stdout)
        for expected in (self.OLD_HASH, self.NEW_HASH, self.PIN_URL, "Upstream re-uploaded"):
            self.assertIn(expected, result.stdout)
        manifest_out = json.loads((self.repo / "artifacts/auth/v1.0.0/linux-amd64/manifest.json").read_text())
        self.assertEqual(manifest_out["nix_derived_hashes"]["vendor_hash"], self.NEW_HASH)
        self.assertEqual(manifest_out["nix_pinned_urls"]["vendor_hash"], self.PIN_URL)
        calls = self.nix_calls()
        # Still a pin: the replacement is never re-probed, and the runtime
        # build consumed exactly the replacement hash.
        self.assertFalse(any("dependencyProbes" in " ".join(call["args"]) for call in calls))
        self.assertEqual(calls[-1]["release"]["hashes"]["vendor_hash"], self.NEW_HASH)

    def test_replaced_pin_still_fails_loudly_when_upstream_changes_again(self):
        self.write_replacements([self.replacement_entry()])
        result = self.build("v1.0.0", FAKE_HASH_MISMATCH="1", **self.publish_old_hash())
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("[slim] ERROR: pinned hash for vendor_hash", result.stderr)
        self.assertIn(self.NEW_HASH, result.stderr)
        self.assertIn("reviewed replacement of " + self.OLD_HASH, result.stderr)
        self.assertIn("upstream artifact changed", result.stderr)
        self.assertFalse(any("dependencyProbes" in " ".join(call["args"]) for call in self.nix_calls()))

    def assert_published_hash_pinned_despite_replacements(self, entries):
        self.write_replacements(entries)
        result = self.build("v1.0.0", **self.publish_old_hash())
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertNotIn("upstream replacement", result.stdout)
        manifest_out = json.loads((self.repo / "artifacts/auth/v1.0.0/linux-amd64/manifest.json").read_text())
        self.assertEqual(manifest_out["nix_derived_hashes"]["vendor_hash"], self.OLD_HASH)
        self.assertFalse(any("dependencyProbes" in " ".join(call["args"]) for call in self.nix_calls()))

    def test_replacement_for_a_different_url_is_ignored(self):
        self.assert_published_hash_pinned_despite_replacements(
            [self.replacement_entry(url="https://example.test/vendor-other.tar.gz")])

    def test_replacement_for_a_different_replaced_hash_is_ignored(self):
        self.assert_published_hash_pinned_despite_replacements(
            [self.replacement_entry(replaced="sha256-" + "X" * 43 + "=")])

    def test_malformed_replacements_fail_before_any_nix_build(self):
        entry = self.replacement_entry()
        cases = {
            "not json": "{",
            "not a list": {"url": self.PIN_URL},
            "entry not an object": ["x"],
            "missing key": [{k: v for k, v in entry.items() if k != "reason"}],
            "extra key": [{**entry, "note": "x"}],
            "empty reason": [{**entry, "reason": ""}],
            "replaced not sri": [{**entry, "replaced": "deadbeef"}],
            "replacement not sha256": [{**entry, "replacement": "sha512-" + "N" * 43 + "="}],
            "replaced equals replacement": [{**entry, "replacement": self.OLD_HASH}],
            "duplicate url and replaced": [entry, {**entry, "replacement": "sha256-" + "M" * 43 + "="}],
        }
        for name, content in cases.items():
            with self.subTest(name):
                self.trace.unlink(missing_ok=True)
                self.write_replacements(content)
                result = self.build("v1.0.0", **self.publish_old_hash())
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("[slim] ERROR:", result.stderr)
                self.assertIn("upstream-replacements.json", result.stderr)
                self.assertFalse((self.repo / "artifacts/auth/v1.0.0/linux-amd64/rootfs").exists())
                # Only the pinnedProbes eval ran; no probe and no runtime build.
                self.assertEqual(len(self.nix_calls()), 1)

    def test_release_listing_failure_fails_closed_without_probing(self):
        gh_env = self.write_fake_gh([], list_fails=True)
        result = self.build("v1.0.0", **gh_env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("[slim] ERROR:", result.stderr)
        self.assertIn("could not list published releases", result.stderr)
        self.assertFalse((self.repo / "artifacts/auth/v1.0.0/linux-amd64/rootfs").exists())
        # Fails before the probe loop ever runs: the only Nix call made is
        # the pinnedProbes eval that preceded the (failing) GitHub lookup.
        calls = [json.loads(line) for line in self.trace.read_text().splitlines()]
        self.assertEqual(len(calls), 1)

    def test_manifest_download_failure_fails_closed(self):
        pinned_hash = "sha256-PinnedPinnedPinnedPinnedPinnedPinnedPinnedAA="
        manifest = {
            "service": "auth", "version": "v1.0.0-r0", "platform": "linux/amd64",
            "nix_derived_hashes": {"vendor_hash": pinned_hash},
        }
        gh_env = self.write_fake_gh(["auth-v1.0.0-r0"], manifest_tag="auth-v1.0.0-r0",
                                     manifest_data=manifest, download_fails=True)
        result = self.build("v1.0.0", **gh_env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("[slim] ERROR:", result.stderr)
        self.assertIn("could not download", result.stderr)
        self.assertIn("auth-v1.0.0-r0", result.stderr)
        self.assertFalse((self.repo / "artifacts/auth/v1.0.0/linux-amd64/rootfs").exists())
        calls = [json.loads(line) for line in self.trace.read_text().splitlines()]
        self.assertEqual(len(calls), 1)


class PostgrestAssetTest(unittest.TestCase):
    """prepare-nix-release.sh reads the Botan version a PostgREST release binary links."""

    LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB = 0xC, 0x80000018
    BOTAN_13 = "/opt/homebrew/opt/botan/lib/libbotan-3.13.dylib"
    BOTAN_14 = "/opt/homebrew/opt/botan/lib/libbotan-3.14.dylib"
    SYSTEM = ("/usr/lib/libSystem.B.dylib", (1351, 0, 0))
    PG = ("@rpath/libpq.5.dylib", (5, 0, 0))

    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp(prefix="slim-postgrest-asset-test."))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.repo = self.tmp / "repo"
        (self.repo / "services/postgrest").mkdir(parents=True)
        (self.repo / "scripts").symlink_to(ROOT / "scripts")
        (self.repo / "services/postgrest/recipe.env").write_text(
            'SOURCE_DIR="sources/postgrest"\nSOURCE_REF="${SOURCE_REF:-v17.1}"\n')
        source = self.repo / "sources/postgrest"
        source.mkdir(parents=True)
        for args in (("init", "-q"), ("config", "user.name", "Fixture"),
                     ("config", "user.email", "fixture@example.test")):
            subprocess.check_call(["git", "-C", str(source), *args])
        (source / "version.txt").write_text("postgrest")
        for args in (("add", "version.txt"), ("commit", "-qm", "fixture"),
                     ("tag", "v16.8"), ("tag", "v17.1")):
            subprocess.check_call(["git", "-C", str(source), *args])
        # The release asset URL is validated against GitHub, so serve the
        # fixture archive by answering that exact URL from urllib.
        shim = self.tmp / "shim"
        shim.mkdir()
        (shim / "sitecustomize.py").write_text(
            "import os, urllib.request\n"
            "_urlopen = urllib.request.urlopen\n"
            "def urlopen(request, *args, **kwargs):\n"
            "    url = request if isinstance(request, str) else request.full_url\n"
            "    if url == os.environ.get('FAKE_ASSET_URL'):\n"
            "        return open(os.environ['FAKE_ASSET_FILE'], 'rb')\n"
            "    return _urlopen(request, *args, **kwargs)\n"
            "urllib.request.urlopen = urlopen\n")
        self.shim = shim

    def macho(self, dylibs, magic=0xFEEDFACF):
        commands = b""
        for name, (x, y, z), *cmd in dylibs:
            raw = name.encode() + b"\0"
            raw += b"\0" * (-len(raw) % 8)
            commands += struct.pack("<IIIIII", cmd[0] if cmd else self.LC_LOAD_DYLIB,
                                    24 + len(raw), 24, 2, x << 16 | y << 8 | z, 0x10000) + raw
        header = struct.pack("<IIIIIIII", magic, 0x0100000C, 0, 2, len(dylibs), len(commands), 0, 0)
        return header + commands + b"\0" * 32

    def prepare(self, version, binary, digest=None):
        repository = "supabase/postgrest" if int(version[1:].split(".")[0]) % 2 else "PostgREST/postgrest"
        name = f"postgrest-{version}-macos-aarch64.tar.xz"
        archive = self.tmp / name
        with tarfile.open(archive, "w:xz") as tar:
            for member, content in (("README", b"readme"), ("postgrest", binary)):
                info = tarfile.TarInfo(member)
                info.size = len(content)
                info.mode = 0o755
                tar.addfile(info, io.BytesIO(content))
        url = f"https://github.com/{repository}/releases/download/{version}/{name}"
        sha = digest or __import__("hashlib").sha256(archive.read_bytes()).hexdigest()
        release_dir = self.tmp / f"release-{version}"
        env = dict(os.environ, SOURCE_REF=version, UPSTREAM_ASSET_URL=url, UPSTREAM_ASSET_SHA256=sha,
                   FAKE_ASSET_URL=url, FAKE_ASSET_FILE=str(archive), PYTHONPATH=str(self.shim),
                   SERVICE_RELEASE_CONFIG=str(ROOT / ".github/service-release-sources.json"))
        result = subprocess.run(["bash", str(self.repo / "scripts/prepare-nix-release.sh"),
                                 "postgrest", version, str(release_dir)],
                                env=env, text=True, capture_output=True)
        release = release_dir / "release.json"
        return result, json.loads(release.read_text()) if release.exists() else None

    def assert_prepared(self, result, release):
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertTrue(release["assetUrl"].endswith(".tar.xz"))
        self.assertTrue(release["assetHash"].startswith("sha256-"))

    def test_fork_binary_linking_botan_records_its_exact_version(self):
        result, release = self.prepare("v17.1", self.macho([self.SYSTEM, self.PG, (self.BOTAN_13, (3013, 13, 0))]))
        self.assert_prepared(result, release)
        self.assertEqual(release["botanVersion"], "3.13.0")
        result, release = self.prepare("v17.1", self.macho([(self.BOTAN_14, (3014, 14, 1), self.LC_LOAD_WEAK_DYLIB)]))
        self.assert_prepared(result, release)
        self.assertEqual(release["botanVersion"], "3.14.1")

    def test_binary_without_botan_records_none(self):
        result, release = self.prepare("v16.8", self.macho([self.SYSTEM, self.PG]))
        self.assert_prepared(result, release)
        self.assertNotIn("botanVersion", release)

    def assert_rejected(self, binary, message, digest=None):
        result, release = self.prepare("v17.1", binary, digest)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(message, result.stderr)
        self.assertNotIn("botanVersion", release or {})
        self.assertNotIn("assetHash", release or {})

    def test_botan_current_version_must_match_the_dylib_name(self):
        for current in ((3014, 13, 0), (3013, 14, 0)):
            with self.subTest(current=current):
                self.assert_rejected(self.macho([(self.BOTAN_13, current)]), "does not match Botan 3.13")

    def test_more_than_one_botan_reference_fails(self):
        self.assert_rejected(self.macho([(self.BOTAN_13, (3013, 13, 0)), (self.BOTAN_14, (3014, 14, 1))]),
                             "more than one Botan dylib")

    def test_non_thin_64_bit_binary_fails(self):
        self.assert_rejected(self.macho([self.PG], magic=0xFEEDFACE), "thin 64-bit")
        self.assert_rejected(b"\xca\xfe\xba\xbe" + b"\0" * 60, "thin 64-bit")

    def test_asset_bytes_must_match_the_digest(self):
        self.assert_rejected(self.macho([self.PG]), "does not match its SHA-256", digest="0" * 64)

unittest.main()
PY
