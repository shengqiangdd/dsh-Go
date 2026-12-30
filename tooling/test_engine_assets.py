"""Tests for tooling/engine_assets.py (no network, no build)."""

import hashlib
import json
import os
import tempfile
import unittest

from engine_assets import EngineAssetsError, build_feed, main, next_sequence

ARCHIVE_NAME = "engine-arm64-v8a-r16-dsh0.3.1-abc.tar.xz"


def manifest(abi="arm64-v8a", runtime="r16-dsh0.3.1-abc", sha="a" * 64):
    return {
        "schema": 2,
        "abi": abi,
        "runtimeVersion": runtime,
        "dshVersion": "0.3.1",
        "nodeVersion": "24.22.3",
        "ubuntuVersion": "24.04.5",
        "upgrade": {"schema": 1, "baseId": "b" * 64, "ubuntuVersion": "24.04.5", "paths": []},
        "layers": {"engine": {"asset": "engine-%s.tar.xz" % abi, "sha256": sha, "bytes": 123}},
    }


class EngineAssetsTest(unittest.TestCase):
    def test_build_feed_appends_and_counts_sequence(self):
        previous = {"schema": 1, "abi": "arm64-v8a", "offers": [{"sequence": 7, "runtimeVersion": "old"}]}
        feed = build_feed(manifest(), previous, published_at="2026-12-20T00:00:00Z")
        self.assertEqual([o["sequence"] for o in feed["offers"]], [7, 8])
        offer = feed["offers"][-1]
        self.assertEqual(offer["archive"]["name"], ARCHIVE_NAME)
        self.assertEqual(offer["archive"]["sha256"], "a" * 64)
        self.assertEqual(offer["baseId"], "b" * 64)
        self.assertEqual(offer["publishedAt"], "2026-12-20T00:00:00Z")

    def test_first_offer_is_sequence_one(self):
        self.assertEqual(next_sequence(None), 1)
        self.assertEqual(build_feed(manifest())["offers"][0]["sequence"], 1)

    def test_duplicate_runtime_version_is_refused(self):
        previous = {"schema": 1, "abi": "arm64-v8a", "offers": [{"sequence": 1, "runtimeVersion": "r16-dsh0.3.1-abc"}]}
        with self.assertRaises(EngineAssetsError):
            build_feed(manifest(), previous)

    def test_wrong_abi_or_schema_is_refused(self):
        with self.assertRaises(EngineAssetsError):
            build_feed(manifest(abi="x86_64"), {"schema": 1, "abi": "arm64-v8a", "offers": []})
        bad = manifest()
        bad["schema"] = 1
        with self.assertRaises(EngineAssetsError):
            build_feed(bad)

    def test_unusable_runtime_version_is_refused(self):
        with self.assertRaises(EngineAssetsError):
            build_feed(manifest(runtime="r16/dsh"))

    def test_main_publishes_archive_under_versioned_name(self):
        with tempfile.TemporaryDirectory() as tmp:
            data = b"engine archive bytes"
            digest = hashlib.sha256(data).hexdigest()
            m = manifest(sha=digest)
            m["layers"]["engine"]["bytes"] = len(data)
            mpath = os.path.join(tmp, "manifest.json")
            out = os.path.join(tmp, "engine", "arm64-v8a", "update.json")
            archive = os.path.join(tmp, "engine-arm64-v8a.tar.xz")
            with open(mpath, "w") as f:
                json.dump(m, f)
            with open(archive, "wb") as f:
                f.write(data)
            main(["--manifest", mpath, "--out", out, "--archive", archive])
            feed = json.load(open(out))
            offer = feed["offers"][0]
            self.assertEqual(offer["sequence"], 1)
            self.assertEqual(offer["archive"]["name"], ARCHIVE_NAME)
            published = os.path.join(os.path.dirname(out), ARCHIVE_NAME)
            self.assertEqual(open(published, "rb").read(), data)
            sums = os.path.join(os.path.dirname(out), "SHA256SUMS")
            lines = open(sums).read()
            self.assertIn("update.json", lines)
            self.assertIn(ARCHIVE_NAME, lines)

    def test_wrong_archive_is_refused_before_writing_sums(self):
        with tempfile.TemporaryDirectory() as tmp:
            mpath = os.path.join(tmp, "manifest.json")
            out = os.path.join(tmp, "engine", "arm64-v8a", "update.json")
            archive = os.path.join(tmp, "engine-arm64-v8a.tar.xz")
            with open(mpath, "w") as f:
                json.dump(manifest(), f)
            with open(archive, "wb") as f:
                f.write(b"x")
            with self.assertRaises(EngineAssetsError):
                main(["--manifest", mpath, "--out", out, "--archive", archive])
            self.assertFalse(os.path.exists(os.path.join(os.path.dirname(out), "SHA256SUMS")))


if __name__ == "__main__":
    unittest.main()
