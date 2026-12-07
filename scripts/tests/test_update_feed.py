"""Static update-index generation, validation, atomic ref update and routing. No network.

The update index contract lives in docs/build-release.md, "软件更新静态索引（v1）".
The valid sample shared with the future macOS fixtures is
scripts/tests/fixtures/update-feed-v1.json; invalid variants are built here.
"""
import base64
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.parse


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import release_bundle  # noqa: E402
import update_feed  # noqa: E402

sys.path.insert(0, str(ROOT / "core" / "_vendor"))
try:
    import yaml  # vendored PyYAML
finally:
    sys.path.remove(str(ROOT / "core" / "_vendor"))

FIXTURE = Path(__file__).parent / "fixtures" / "update-feed-v1.json"
WORKFLOW_PATH = ROOT / ".github/workflows/packages.yml"
WORKFLOW = yaml.safe_load(WORKFLOW_PATH.read_text(encoding="utf-8"))
JOBS = WORKFLOW["jobs"]
TRIGGERS = WORKFLOW["on"] if "on" in WORKFLOW else WORKFLOW[True]
STABLE_SHA = "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0"
DEV_SHA = "669082bf66ee59a6bafd8df2adbcf89bd2a89e82"


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def manifest_bytes(document):
    return (json.dumps(document, ensure_ascii=False, sort_keys=True, indent=2) + "\n").encode("utf-8")


def payload_of(label, size):
    seed = (label + "|").encode()
    return (seed * (size // len(seed) + 1))[:size]


class FakeAPI:
    """The slice of the GitHub API the reconciler uses, with mutable failure injection."""

    repository = "test/private"

    def __init__(self):
        self.releases = {}
        self.order = []
        self.asset_content = {}
        self.latest_tag = None
        self.annotations = {}
        self.tags = {}
        self.blobs = {}
        self.trees = {}
        self.commits = {}
        self.refs = {}
        self.requests = []
        self.writes = []
        self.streams = []
        self.conflicts = 0
        self.before_conflict = None
        self.page_failure = None
        self.tamper_next_blob = False
        self.tamper_blobs = set()
        self.tree_truncated = False
        self.stream_failure = None
        self._next = 100

    def next_sha(self, prefix):
        self._next += 1
        return (prefix + ("%x" % self._next)).ljust(40, "0")[:40]

    def add_release(self, tag, source_sha, build, channel, body=None, sizes=(1200, 3400),
                    digests=True, draft=False, prerelease=None):
        version = tag[1:]
        apk = "KaneoPilot-%s-android.apk" % version
        dmg = "KaneoPilot-%s-macos-arm64.dmg" % version
        packages = {apk: payload_of(tag + " apk", sizes[0]), dmg: payload_of(tag + " dmg", sizes[1])}
        artifacts = [
            {"platform": "android", "name": apk, "version": version, "source_sha": source_sha,
             "build_number": build, "size": len(packages[apk]), "sha256": sha256_bytes(packages[apk]),
             "signature_sha256": "b" * 64, "signature_type": "certificate-sha256", "architectures": ["any"]},
            {"platform": "macos", "name": dmg, "version": version, "source_sha": source_sha,
             "build_number": build, "size": len(packages[dmg]), "sha256": sha256_bytes(packages[dmg]),
             "signature_sha256": "c" * 64, "signature_type": "codedirectory-sha256", "architectures": ["arm64"]},
        ]
        manifest = {"version": version, "tag": tag, "source_sha": source_sha, "build_number": build,
                    "artifacts": artifacts,
                    "macos_requirements": "macOS 14+, Apple Silicon only; bundled Python runtime; Git/Plus as configured; ad-hoc signed, not notarized"}
        if channel == "dev":
            manifest.update({"channel": "dev", "base_version": version.split("-", 1)[0], "branch": "dev"})
        manifest_raw = manifest_bytes(manifest)
        sums = "".join("%s  %s\n" % (item["sha256"], item["name"]) for item in artifacts)
        sums += "%s  manifest.json\n" % sha256_bytes(manifest_raw)
        sums_raw = sums.encode("utf-8")
        assets = []
        for name, content in ((apk, packages[apk]), (dmg, packages[dmg]),
                              ("manifest.json", manifest_raw), ("SHA256SUMS", sums_raw)):
            asset = {"name": name, "id": self._next + 1, "size": len(content),
                     "browser_download_url": update_feed.asset_url(tag, name)}
            self._next += 1
            if name in packages and digests:
                asset["digest"] = "sha256:" + sha256_bytes(content)
            self.asset_content[asset["id"]] = content
            assets.append(asset)
        release = {"id": self._next + 1, "tag_name": tag, "draft": draft,
                   "prerelease": channel == "dev" if prerelease is None else prerelease,
                   "body": body if body is not None else "默认公开说明：%s。" % tag,
                   "html_url": update_feed.page_url(tag), "assets": assets}
        self._next += 1
        self.releases[tag] = release
        self.order.append(tag)
        annotation_sha = self.next_sha("a")
        self.annotations[annotation_sha] = {"tag": tag, "object": {"type": "commit", "sha": source_sha},
                                            "message": "发布说明：%s" % tag}
        self.tags[tag] = {"object": {"type": "tag", "sha": annotation_sha}}
        if channel == "stable" and self.latest_tag is None:
            self.latest_tag = tag
        return release

    def publish_index_commit(self, head, tree_entries, message="external writer"):
        """A simulated concurrent writer: commit + moved ref, no API write records."""
        commit = self.next_sha("e")
        tree = self.next_sha("d")
        self.trees[tree] = [dict(entry) for entry in tree_entries]
        self.commits[commit] = {"sha": commit, "tree": {"sha": tree}, "parents": [head] if head else []}
        self.refs["heads/updates"] = commit
        return commit

    def commit_blob(self, content, other_files=()):
        """Create a branch state directly, as an earlier run would have."""
        entries = []
        for name, data in other_files:
            blob = self.next_sha("b")
            self.blobs[blob] = data
            entries.append({"path": name, "mode": "100644", "type": "blob", "sha": blob})
        blob = self.next_sha("b")
        self.blobs[blob] = content
        entries.append({"path": "channels.json", "mode": "100644", "type": "blob", "sha": blob})
        return self.publish_index_commit(self.refs.get("heads/updates"), entries)

    def request(self, method, path, data=None, binary=False, upload=None):
        self.requests.append((method, path))
        if method != "GET":
            self.writes.append((method, path))
        if method == "GET" and path.endswith("/releases/latest"):
            return self.releases.get(self.latest_tag) if self.latest_tag else None
        if method == "GET" and "/releases?" in path:
            page = int(urllib.parse.parse_qs(urllib.parse.urlsplit(path).query)["page"][0])
            if self.page_failure == page:
                raise RuntimeError("GitHub GET failed (500): " + path)
            items = [self.releases[tag] for tag in self.order]
            return items[(page - 1) * 100:page * 100]
        if method == "GET" and "/git/ref/tags/" in path:
            return self.tags.get(urllib.parse.unquote(path.rsplit("/", 1)[1]))
        if method == "GET" and "/git/tags/" in path:
            return self.annotations.get(path.rsplit("/", 1)[1])
        if method == "GET" and "/releases/assets/" in path:
            return self.asset_content.get(int(path.rsplit("/", 1)[1].split("?")[0]))
        if method == "GET" and "/assets?" in path:
            release_id = int(path.split("/releases/")[1].split("/")[0])
            release = next(item for item in self.releases.values() if item["id"] == release_id)
            page = int(urllib.parse.parse_qs(urllib.parse.urlsplit(path).query)["page"][0])
            return release["assets"][(page - 1) * 100:page * 100]
        if method == "GET" and path == "/repos/SakuraLoveSmile/KaneoPilot/git/ref/heads/updates":
            sha = self.refs.get("heads/updates")
            return {"ref": "refs/heads/updates", "object": {"type": "commit", "sha": sha}} if sha else None
        if method == "GET" and "/git/commits/" in path:
            return self.commits.get(path.rsplit("/", 1)[1])
        if method == "GET" and "/git/trees/" in path:
            sha = path.rsplit("/", 1)[1]
            if sha not in self.trees:
                return None
            listing = {"sha": sha, "tree": self.trees[sha]}
            if self.tree_truncated:
                listing["truncated"] = True
            return listing
        if method == "GET" and "/git/blobs/" in path:
            sha = path.rsplit("/", 1)[1]
            content = self.blobs.get(sha)
            if sha in self.tamper_blobs:
                content = b"tampered read-back"
            if content is None:
                return None
            return {"sha": sha, "encoding": "base64",
                    "content": base64.b64encode(content).decode("ascii")}
        if method == "POST" and path.endswith("/git/blobs"):
            content = base64.b64decode(data["content"])
            sha = self.next_sha("b")
            self.blobs[sha] = content
            if self.tamper_next_blob:
                self.tamper_blobs.add(sha)
                self.tamper_next_blob = False
            return {"sha": sha}
        if method == "POST" and path.endswith("/git/trees"):
            entries = [dict(item) for item in data["tree"]]
            if "base_tree" in data:
                base = [dict(item) for item in self.trees[data["base_tree"]]]
                entries = [item for item in base if item["path"] not in {new["path"] for new in entries}] + entries
            sha = self.next_sha("d")
            self.trees[sha] = entries
            return {"sha": sha}
        if method == "POST" and path.endswith("/git/commits"):
            sha = self.next_sha("e")
            self.commits[sha] = {"sha": sha, "tree": {"sha": data["tree"]},
                                 "parents": list(data.get("parents") or [])}
            return {"sha": sha}
        if method == "POST" and path.rstrip("/").endswith("/git/refs"):
            if self.conflicts > 0:
                self.conflicts -= 1
                if self.before_conflict:
                    self.before_conflict()
                raise RuntimeError("GitHub POST failed (422): " + path)
            if data["ref"] != "refs/heads/updates" or "heads/updates" in self.refs:
                raise RuntimeError("GitHub POST failed (422): " + path)
            self.refs["heads/updates"] = data["sha"]
            return {"ref": data["ref"], "object": {"sha": data["sha"]}}
        if method == "PATCH" and path.endswith("/git/refs/heads/updates"):
            if data.get("force") is not False:
                raise AssertionError("the ref update must not force")
            if self.conflicts > 0:
                self.conflicts -= 1
                if self.before_conflict:
                    self.before_conflict()
                raise RuntimeError("GitHub PATCH failed (409): " + path)
            current = self.refs.get("heads/updates")
            if self.commits[data["sha"]]["parents"] != ([current] if current else []):
                raise RuntimeError("GitHub PATCH failed (422): " + path)
            self.refs["heads/updates"] = data["sha"]
            return {"ref": "refs/heads/updates", "object": {"sha": data["sha"]}}
        raise AssertionError((method, path))

    @contextlib.contextmanager
    def stream(self, path):
        self.streams.append(path)
        if self.stream_failure is not None:
            raise self.stream_failure
        yield io.BytesIO(self.asset_content[int(path.rsplit("/", 1)[1])])

    def channels(self):
        """Parse the current branch's channels.json from the fake Git objects."""
        head = self.refs["heads/updates"]
        tree = self.commits[head]["tree"]["sha"]
        entry = next(item for item in self.trees[tree] if item["path"] == "channels.json")
        return json.loads(self.blobs[entry["sha"]].decode("utf-8"))


class FeedCase(unittest.TestCase):
    def setUp(self):
        self.api = FakeAPI()
        self.api.add_release("v0.6.0", STABLE_SHA, 500, "stable")
        self.api.add_release("v0.6.2-dev.551", DEV_SHA, 551, "dev")

    def reconcile(self, **options):
        options.setdefault("log", lambda message: None)
        return update_feed.reconcile(self.api, **options)

    def writes(self):
        return [(method, path) for method, path in self.api.writes]


class FirstRunTests(FeedCase):
    """A1: first index, multi-page list, drafts/test ignored, no unrelated writes."""

    def test_first_run_creates_an_index_with_stable_and_dev(self):
        result = self.reconcile()
        self.assertEqual(result["status"], "updated")
        self.assertEqual([method for method, _ in self.writes()], ["POST", "POST", "POST", "POST"])
        paths = [path for _, path in self.writes()]
        self.assertTrue(paths[0].endswith("/git/blobs"), paths)
        self.assertTrue(paths[1].endswith("/git/trees"), paths)
        self.assertTrue(paths[2].endswith("/git/commits"), paths)
        self.assertTrue(paths[3].rstrip("/").endswith("/git/refs"), paths)
        head = self.api.refs["heads/updates"]
        self.assertEqual(self.api.commits[head]["parents"], [])
        document = self.api.channels()
        update_feed.validate_feed(document)
        self.assertEqual(document["schema_version"], 1)
        self.assertEqual(document["repository"], "SakuraLoveSmile/KaneoPilot")
        self.assertEqual(document["channels"]["stable"]["release"]["tag_name"], "v0.6.0")
        self.assertEqual(document["channels"]["dev"]["release"]["tag_name"], "v0.6.2-dev.551")
        stable = document["channels"]["stable"]
        self.assertEqual(stable["source_sha"], STABLE_SHA)
        self.assertIs(stable["release"]["prerelease"], False)
        self.assertIs(document["channels"]["dev"]["release"]["prerelease"], True)
        dev = document["channels"]["dev"]
        self.assertEqual((dev["source_sha"], dev["build_number"]), (DEV_SHA, 551))
        names = sorted(item["name"] for item in dev["release"]["assets"])
        self.assertEqual(names, sorted([
            "KaneoPilot-0.6.2-dev.551-android.apk", "KaneoPilot-0.6.2-dev.551-macos-arm64.dmg",
            "manifest.json", "SHA256SUMS"]))
        for item in dev["release"]["assets"]:
            self.assertEqual(item["browser_download_url"], update_feed.asset_url("v0.6.2-dev.551", item["name"]))
            self.assertGreater(item["size"], 0)
        manifest_raw = self.api.asset_content[self.api.releases["v0.6.2-dev.551"]["assets"][2]["id"]]
        self.assertEqual(dev["manifest_sha256"], sha256_bytes(manifest_raw))
        # No release, tag, or other branch was written; only the four git data calls.
        self.assertFalse([path for _, path in self.writes() if "/releases" in path or "/git/tags" in path])

    def test_release_list_pagination_selects_the_highest_dev_across_pages(self):
        api = FakeAPI()
        api.add_release("v0.6.0", STABLE_SHA, 500, "stable")
        for patch in range(1, 100):
            api.add_release("v0.5.%d-dev.7" % patch, "d" * 40, 7, "dev")
        api.add_release("v0.6.2-dev.551", DEV_SHA, 551, "dev")  # page 2 of 102 releases
        result = update_feed.reconcile(api, log=lambda message: None)
        self.assertEqual(result["status"], "updated")
        self.assertEqual(api.channels()["channels"]["dev"]["release"]["tag_name"], "v0.6.2-dev.551")
        pages = [path for method, path in api.requests if "/releases?" in path]
        self.assertEqual(len(pages), 2, pages)

    def test_drafts_test_tags_and_non_prerelease_entries_are_ignored(self):
        self.api.add_release("v9.9.9-dev.9", "e" * 40, 9, "dev", draft=True)
        self.api.add_release("v8.8.8-dev.8", "e" * 40, 8, "dev", prerelease=False)
        self.api.add_release("v7.0.0-test.1", "e" * 40, 1, "dev", prerelease=True)
        self.reconcile()
        self.assertEqual(self.api.channels()["channels"]["dev"]["release"]["tag_name"], "v0.6.2-dev.551")


class RepeatRunTests(FeedCase):
    """A2: reruns are idempotent, no downgrades, identities of a tag are immutable."""

    def test_a_rerun_without_content_change_writes_nothing_even_with_a_new_timestamp(self):
        self.reconcile()
        self.api.writes.clear()
        self.api.requests.clear()
        result = self.reconcile()
        self.assertEqual(result["status"], "unchanged")
        self.assertEqual(self.api.writes, [])

    def test_a_body_change_is_allowed_and_updates_only_the_index(self):
        self.reconcile()
        self.api.releases["v0.6.0"]["body"] = "0.6.0 正式版：补充安装前检查说明。"
        self.api.writes.clear()
        result = self.reconcile()
        self.assertEqual(result["status"], "updated")
        self.assertEqual(self.api.channels()["channels"]["stable"]["release"]["body"],
                         "0.6.0 正式版：补充安装前检查说明。")
        self.assertFalse([path for _, path in self.api.writes if "/releases" in path])

    def test_an_older_run_cannot_move_a_channel_backwards(self):
        self.reconcile()
        document = self.api.channels()
        del self.api.releases["v0.6.2-dev.551"]  # the newer dev disappeared from the source list
        self.api.order.remove("v0.6.2-dev.551")
        with self.assertRaisesRegex(update_feed.FeedError, "不得倒退|不得静默消失"):
            update_feed.reconcile(self.api, log=lambda message: None)
        self.assertEqual(self.api.channels(), document)

    def test_merge_rejects_identity_changes_of_the_same_tag(self):
        document = json.loads(FIXTURE.read_text(encoding="utf-8"))
        fresh = json.loads(FIXTURE.read_text(encoding="utf-8"))
        fresh["channels"]["stable"]["manifest_sha256"] = "f" * 64
        with self.assertRaisesRegex(update_feed.FeedError, "身份发生变化"):
            update_feed.merge(document, fresh)
        fresh = json.loads(FIXTURE.read_text(encoding="utf-8"))
        fresh["channels"]["stable"]["release"]["assets"][0]["size"] += 1
        with self.assertRaisesRegex(update_feed.FeedError, "身份发生变化"):
            update_feed.merge(document, fresh)


class ConflictTests(FeedCase):
    """A3: non-forced updates, one recompute on a ref conflict, other files preserved."""

    def test_a_ref_conflict_rereads_and_preserves_other_tree_files(self):
        self.reconcile()
        self.api.add_release("v0.6.3-dev.600", "f" * 40, 600, "dev")
        head = self.api.refs["heads/updates"]

        def concurrent_writer():
            blob = self.api.next_sha("b")
            self.api.blobs[blob] = b"external notes\n"
            tree = self.api.next_sha("d")
            base = [dict(item) for item in self.api.trees[self.api.commits[head]["tree"]["sha"]]]
            self.api.trees[tree] = base + [{"path": "notes.txt", "mode": "100644", "type": "blob", "sha": blob}]
            commit = self.api.next_sha("e")
            self.api.commits[commit] = {"sha": commit, "tree": {"sha": tree}, "parents": [head]}
            self.api.refs["heads/updates"] = commit

        self.api.before_conflict = concurrent_writer
        self.api.conflicts = 1
        result = self.reconcile()
        self.assertEqual(result["status"], "updated")
        tree = self.api.commits[result["commit"]]["tree"]["sha"]
        paths = sorted(item["path"] for item in self.api.trees[tree])
        self.assertEqual(paths, ["channels.json", "notes.txt"])
        self.assertEqual(self.api.channels()["channels"]["dev"]["release"]["tag_name"], "v0.6.3-dev.600")

    def test_a_first_creation_race_retries_by_merging_into_the_new_branch(self):
        api = FakeAPI()
        api.add_release("v0.6.0", STABLE_SHA, 500, "stable")

        def rival_creator():
            blob = api.next_sha("b")
            api.blobs[blob] = b"rival file\n"
            tree = api.next_sha("d")
            api.trees[tree] = [{"path": "rival.txt", "mode": "100644", "type": "blob", "sha": blob}]
            commit = api.next_sha("e")
            api.commits[commit] = {"sha": commit, "tree": {"sha": tree}, "parents": []}
            api.refs["heads/updates"] = commit

        api.before_conflict = rival_creator
        api.conflicts = 1
        result = update_feed.reconcile(api, log=lambda message: None)
        self.assertEqual(result["status"], "updated")
        tree = api.commits[result["commit"]]["tree"]["sha"]
        self.assertEqual(sorted(item["path"] for item in api.trees[tree]), ["channels.json", "rival.txt"])

    def test_persistent_conflicts_fail_without_forcing(self):
        self.reconcile()
        self.api.add_release("v0.6.3-dev.600", "f" * 40, 600, "dev")
        head = self.api.refs["heads/updates"]
        self.api.conflicts = 2
        with self.assertRaisesRegex(update_feed.FeedError, "并发冲突"):
            update_feed.reconcile(self.api, log=lambda message: None)
        self.assertEqual(self.api.refs["heads/updates"], head)

    def test_an_existing_branch_without_the_file_gets_it_and_keeps_other_files(self):
        blob = self.api.next_sha("b")
        self.api.blobs[blob] = b"keep me\n"
        self.api.publish_index_commit(None, [{"path": "README.txt", "mode": "100644", "type": "blob", "sha": blob}])
        result = self.reconcile()
        self.assertEqual(result["status"], "updated")
        tree = self.api.commits[result["commit"]]["tree"]["sha"]
        self.assertEqual(sorted(item["path"] for item in self.api.trees[tree]),
                         ["README.txt", "channels.json"])

    def test_a_read_back_mismatch_fails_the_run(self):
        self.api.tamper_next_blob = True
        with self.assertRaisesRegex(update_feed.FeedError, "读回"):
            self.reconcile()


class FailureTests(FeedCase):
    """A4: every candidate/format failure stops before the ref write."""

    def assert_no_writes(self):
        self.assertEqual(self.api.writes, [])

    def test_a_missing_asset_on_the_highest_candidate_never_falls_back(self):
        self.api.add_release("v0.6.1-dev.540", "f" * 40, 540, "dev")  # a usable older candidate
        self.api.releases["v0.6.2-dev.551"]["assets"].pop()
        with self.assertRaisesRegex(update_feed.FeedError, "资产集合"):
            self.reconcile()
        self.assert_no_writes()

    def test_a_digest_mismatch_stops_before_the_ref_write(self):
        self.api.releases["v0.6.0"]["assets"][0]["digest"] = "sha256:" + "0" * 64
        with self.assertRaisesRegex(update_feed.FeedError, "digest"):
            self.reconcile()
        self.assert_no_writes()

    def test_a_missing_digest_uses_the_bounded_stream(self):
        self.api.add_release("v0.6.1", "e" * 40, 501, "stable")  # keep only the latest as stable
        self.api.latest_tag = "v0.6.1"
        for release in (self.api.releases["v0.6.1"], self.api.releases["v0.6.2-dev.551"]):
            for asset in release["assets"]:
                asset.pop("digest", None)
        result = self.reconcile()
        self.assertEqual(result["status"], "updated")
        self.assertEqual(len(self.api.streams), 4)  # two packages per candidate

    def test_a_stream_shorter_than_the_declared_size_fails(self):
        self.api.latest_tag = "v0.6.0"
        for asset in self.api.releases["v0.6.0"]["assets"]:
            asset.pop("digest", None)
        apk = self.api.releases["v0.6.0"]["assets"][0]
        self.api.asset_content[apk["id"]] = self.api.asset_content[apk["id"]][:-1]
        with self.assertRaisesRegex(update_feed.FeedError, "少于声明大小"):
            self.reconcile()
        self.assert_no_writes()

    def test_a_moved_tag_stops_before_the_ref_write(self):
        annotation = self.api.annotations[self.api.tags["v0.6.0"]["object"]["sha"]]
        annotation["object"]["sha"] = "9" * 40
        with self.assertRaisesRegex(update_feed.FeedError, "tag no longer"):
            self.reconcile()
        self.assert_no_writes()

    def test_a_release_list_page_failure_stops_before_the_ref_write(self):
        for patch in range(1, 100):
            self.api.add_release("v0.5.%d-dev.7" % patch, "d" * 40, 7, "dev")
        self.api.page_failure = 2
        with self.assertRaisesRegex(update_feed.FeedError, "GitHub GET failed"):
            self.reconcile()
        self.assert_no_writes()

    def test_a_corrupted_existing_index_stops_without_overwriting(self):
        self.api.commit_blob(b"{not json")
        with self.assertRaisesRegex(update_feed.FeedError, "停止刷新"):
            self.reconcile()
        self.assert_no_writes()

    def test_an_unknown_existing_schema_is_named(self):
        self.api.commit_blob(manifest_bytes({"schema_version": 2, "repository": "SakuraLoveSmile/KaneoPilot",
                                             "generated_at": "2026-12-07T00:00:00Z", "channels": {"a": None}}))
        with self.assertRaisesRegex(update_feed.FeedError, "不支持的更新索引格式"):
            self.reconcile()
        self.assert_no_writes()

    def test_a_vanished_source_never_writes_null_over_a_published_channel(self):
        self.reconcile()
        self.api.writes.clear()
        del self.api.releases["v0.6.0"]
        self.api.order.remove("v0.6.0")
        self.api.latest_tag = None
        with self.assertRaisesRegex(update_feed.FeedError, "不得静默消失"):
            update_feed.reconcile(self.api, log=lambda message: None)
        self.assert_no_writes()

    def test_a_truncated_tree_stops_before_the_ref_write(self):
        self.reconcile()
        self.api.writes.clear()
        self.api.tree_truncated = True
        with self.assertRaisesRegex(update_feed.FeedError, "截断"):
            self.reconcile()
        self.assert_no_writes()

    def test_a_streaming_asset_network_failure_is_a_readable_feed_error(self):
        apk = self.api.releases["v0.6.0"]["assets"][0]
        apk.pop("digest")
        self.api.stream_failure = urllib.error.HTTPError(
            apk["browser_download_url"], 404, "Not Found", {}, None)
        with self.assertRaisesRegex(update_feed.FeedError, "生成更新索引失败.*404"):
            self.reconcile()
        self.assert_no_writes()

    def test_a_same_length_tampered_stream_fails_the_hash(self):
        apk = self.api.releases["v0.6.0"]["assets"][0]
        apk.pop("digest", None)
        content = self.api.asset_content[apk["id"]]
        self.api.asset_content[apk["id"]] = b"X" * len(content)
        with self.assertRaisesRegex(update_feed.FeedError, "流式 SHA256 与清单不一致"):
            self.reconcile()
        self.assert_no_writes()

    def test_schema_version_must_be_a_real_integer(self):
        for value in (1.0, 1.5, True):
            with self.subTest(value=value):
                self.api.commit_blob(manifest_bytes({"schema_version": value}))
                with self.assertRaisesRegex(update_feed.FeedError, "不支持的更新索引格式"):
                    self.reconcile()
                self.assert_no_writes()
                self.api.refs.clear()

    def test_other_numeric_fields_reject_floats_and_booleans(self):
        fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))
        for value in (1.0, True):
            for field in ("build_number",):
                with self.subTest(value=value, field=field):
                    document = json.loads(json.dumps(fixture))
                    document["channels"]["stable"][field] = value
                    with self.assertRaisesRegex(update_feed.FeedError, "必须是整数"):
                        update_feed.validate_feed(document)
            with self.subTest(value=value, field="size"):
                document = json.loads(json.dumps(fixture))
                document["channels"]["stable"]["release"]["assets"][0]["size"] = value
                with self.assertRaisesRegex(update_feed.FeedError, "必须是整数"):
                    update_feed.validate_feed(document)

    def test_generated_at_must_be_a_real_calendar_time(self):
        self.api.commit_blob(manifest_bytes({
            "schema_version": 1, "repository": "SakuraLoveSmile/KaneoPilot",
            "generated_at": "2026-99-99T99:99:99Z", "channels": {"stable": None, "dev": None}}))
        with self.assertRaisesRegex(update_feed.FeedError, "有效的 UTC RFC3339"):
            self.reconcile()
        self.assert_no_writes()

    def test_a_non_string_body_is_a_feed_error(self):
        self.api.releases["v0.6.0"]["body"] = 123
        with self.assertRaisesRegex(update_feed.FeedError, "release.body 必须是字符串"):
            self.reconcile()
        self.assert_no_writes()

    def test_dry_run_never_writes(self):
        result = self.reconcile(dry_run=True)
        self.assertEqual(result["status"], "dry-run")
        self.assert_no_writes()
        self.assertNotIn("heads/updates", self.api.refs)

    def test_an_invalid_latest_release_is_rejected(self):
        self.api.releases["v0.6.0"]["prerelease"] = True
        with self.assertRaisesRegex(update_feed.FeedError, "公开正式版"):
            self.reconcile()
        self.assert_no_writes()


class FixtureTests(unittest.TestCase):
    """The shared v1 sample is valid and every digest matches its exact bytes."""

    def setUp(self):
        self.document = json.loads(FIXTURE.read_text(encoding="utf-8"))
        self.fixture = self.document["_fixture"]

    def test_the_fixture_is_a_valid_v1_index(self):
        update_feed.validate_feed(self.document)
        self.assertEqual(set(self.document["channels"]), {"stable", "dev"})
        for channel in ("stable", "dev"):
            self.assertIsNotNone(self.document["channels"][channel])

    def test_manifest_and_sums_bytes_match_the_advertised_digests(self):
        manifests = {item["tag_name"]: item["text"] for item in self.fixture["test_manifests"]}
        sums = {item["tag_name"]: item["text"] for item in self.fixture["test_sha256sums"]}
        for channel, entry in self.document["channels"].items():
            tag = entry["release"]["tag_name"]
            raw = manifests[tag].encode("utf-8")
            self.assertEqual(entry["manifest_sha256"], sha256_bytes(raw), tag)
            assets = {item["name"]: item for item in entry["release"]["assets"]}
            self.assertEqual(assets["manifest.json"]["size"], len(raw), tag)
            self.assertEqual(assets["SHA256SUMS"]["size"], len(sums[tag].encode("utf-8")), tag)
            manifest = json.loads(raw.decode("utf-8"))
            self.assertEqual(manifest["tag"], tag)
            self.assertEqual(manifest["source_sha"], entry["source_sha"])
            self.assertEqual(manifest["build_number"], entry["build_number"])
            for line in sums[tag].splitlines():
                digest, name = line.split("  ", 1)
                if name == "manifest.json":
                    self.assertEqual(digest, entry["manifest_sha256"])
                else:
                    artifact = next(item for item in manifest["artifacts"] if item["name"] == name)
                    self.assertEqual(digest, artifact["sha256"])
                    self.assertEqual(assets[name]["size"], artifact["size"])

    def test_the_fixture_keeps_the_channel_shapes(self):
        stable = json.loads(next(item["text"] for item in self.fixture["test_manifests"]
                                 if item["tag_name"] == "v0.6.0"))
        dev = json.loads(next(item["text"] for item in self.fixture["test_manifests"]
                              if item["tag_name"] == "v0.6.2-dev.551"))
        self.assertNotIn("channel", stable)
        self.assertEqual((dev["channel"], dev["branch"], dev["base_version"]), ("dev", "dev", "0.6.2"))
        self.assertEqual(dev["build_number"], 551)
        self.assertTrue(self.fixture["purpose"])


def route_script():
    for step in JOBS["route"]["steps"]:
        if step.get("id") == "route":
            return step["run"]
    raise AssertionError("route step is missing")


class WorkflowTests(unittest.TestCase):
    """A5: operation routing, refresh skips builds, publish appends the index step."""

    def run_route(self, **environment):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "github-output"
            env = {key: value for key, value in os.environ.items()
                   if not key.startswith(("GITHUB_", "OPERATION", "EVENT", "REF", "CHANNEL",
                                          "BASE_VERSION", "NOTES", "PROBE"))}
            env.update({"GITHUB_OUTPUT": str(output), "PATH": os.environ.get("PATH", "/usr/bin:/bin")})
            env.update(environment)
            result = subprocess.run(["bash", "-c", route_script()], cwd=ROOT, env=env,
                                    capture_output=True, text=True)
            written = {}
            if output.exists():
                written = dict(line.split("=", 1) for line in output.read_text().splitlines() if line)
            return result, written

    def assert_rejected(self, expected, **environment):
        result, written = self.run_route(**environment)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(expected, result.stderr)
        self.assertEqual(written, {})

    def test_the_default_operation_is_build(self):
        result, written = self.run_route(OPERATION="", EVENT="push", REF="refs/heads/dev")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(written, {"operation": "build"})

    def test_refresh_is_rejected_outside_a_manual_run(self):
        self.assert_rejected("workflow_dispatch", OPERATION="refresh-update-index", EVENT="push",
                             REF="refs/heads/dev")

    def test_refresh_only_accepts_dev_or_main(self):
        self.assert_rejected("dev 或 main", OPERATION="refresh-update-index", EVENT="workflow_dispatch",
                             REF="refs/heads/feat/20261207-kp-u03-static-update-feed")

    def test_refresh_rejects_build_parameters(self):
        cases = (("CHANNEL", "dev", "channel=preview"), ("BASE_VERSION", "0.6.2", "base_version"),
                 ("NOTES", "notes", "notes"), ("PROBE", "true", "会话探针"))
        for key, value, expected in cases:
            with self.subTest(key=key):
                environment = dict(OPERATION="refresh-update-index", EVENT="workflow_dispatch",
                                   REF="refs/heads/dev", CHANNEL="preview", BASE_VERSION="",
                                   NOTES="", PROBE="false")
                environment[key] = value
                self.assert_rejected(expected, **environment)

    def test_refresh_routes_on_a_trusted_branch(self):
        for ref in ("refs/heads/dev", "refs/heads/main"):
            with self.subTest(ref=ref):
                result, written = self.run_route(OPERATION="refresh-update-index", EVENT="workflow_dispatch",
                                                 REF=ref, CHANNEL="preview", BASE_VERSION="", NOTES="",
                                                 PROBE="false")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(written, {"operation": "refresh-update-index"})

    def test_the_build_path_stays_gated_on_the_build_operation(self):
        self.assertIn("needs.route.outputs.operation == 'build'", JOBS["identity"]["if"])
        self.assertIn("route", JOBS["identity"]["needs"])
        for name in ("checks", "android", "macos-fixtures", "macos-package", "codex-platforms",
                     "macos-session-fulltext-probe", "publish"):
            self.assertIn("identity", JOBS[name]["needs"], name)

    def test_refresh_is_a_standalone_writer_under_the_publish_lock(self):
        refresh = JOBS["refresh-update-index"]
        self.assertEqual(refresh["needs"], "route")
        self.assertEqual(refresh["if"], "${{ needs.route.outputs.operation == 'refresh-update-index' }}")
        self.assertEqual(refresh["permissions"], {"contents": "write"})
        self.assertEqual(refresh["concurrency"], {"group": "kaneopilot-stable-release",
                                                  "cancel-in-progress": False})
        runs = "\n".join(step.get("run", "") for step in refresh["steps"])
        self.assertIn("python3 scripts/update_feed.py reconcile", runs)
        for forbidden in ("gradlew", "xcodebuild", "release_bundle.py", "build_dmg.sh"):
            self.assertNotIn(forbidden, runs)
        checkout = next(step for step in refresh["steps"] if step.get("uses", "").startswith("actions/checkout"))
        self.assertEqual(checkout["with"]["ref"], "${{ github.sha }}")

    def test_publish_refreshes_the_index_after_publishing_the_release(self):
        steps = [step.get("name") for step in JOBS["publish"]["steps"]]
        publish = steps.index("Publish or verify this build's release")
        refresh = steps.index("Refresh the static update index")
        self.assertLess(publish, refresh)
        step = JOBS["publish"]["steps"][refresh]
        self.assertIn("scripts/update_feed.py reconcile", step["run"])
        self.assertIn("Release 已公开，索引未刷新", step["run"])
        self.assertIn("refresh-update-index", step["run"])
        self.assertEqual(step["env"]["GITHUB_TOKEN"], "${{ github.token }}")
        self.assertEqual(JOBS["publish"]["concurrency"]["group"], "kaneopilot-stable-release")
        self.assertIn("needs.identity.outputs.release == 'true'", JOBS["publish"]["if"])

    def test_manual_operation_is_a_choice_input(self):
        inputs = TRIGGERS["workflow_dispatch"]["inputs"]
        self.assertEqual((inputs["operation"]["type"], inputs["operation"]["default"]),
                         ("choice", "build"))
        self.assertEqual(inputs["operation"]["options"], ["build", "refresh-update-index"])


class CommandLineTests(unittest.TestCase):
    """Writing from a local or self-hosted runner is refused before any network use."""

    def test_local_and_self_hosted_real_writes_are_refused(self):
        for github_actions, runner in (("", ""), ("true", "self-hosted")):
            with self.subTest(runner=runner):
                env = {key: value for key, value in os.environ.items()
                       if not key.startswith(("GITHUB_", "RUNNER_"))}
                env.update({"GITHUB_ACTIONS": github_actions, "RUNNER_ENVIRONMENT": runner,
                            "GITHUB_TOKEN": "unused-fixture-token", "PYTHONDONTWRITEBYTECODE": "1"})
                result = subprocess.run([sys.executable, str(ROOT / "scripts" / "update_feed.py"), "reconcile"],
                                        env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("GitHub-hosted Actions", result.stderr)

    def test_dry_run_skips_the_actions_guard_but_still_requires_a_token(self):
        env = {key: value for key, value in os.environ.items()
               if not key.startswith(("GITHUB_", "RUNNER_"))}
        env.update({"PYTHONDONTWRITEBYTECODE": "1"})
        result = subprocess.run([sys.executable, str(ROOT / "scripts" / "update_feed.py"),
                                 "reconcile", "--dry-run"], env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("GITHUB_TOKEN is required", result.stderr)
        self.assertNotIn("GitHub-hosted Actions", result.stderr)


if __name__ == "__main__":
    unittest.main()