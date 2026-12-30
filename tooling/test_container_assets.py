"""Tests for tooling/container_assets.py (no network, no build)."""

import hashlib
import json
import os
import tempfile
import unittest

from container_assets import ContainerAssetsError, build_feed, main, next_sequence

BASE_NAME = "base-arm64-v8a-r17-dsh0.3.0-abc.tar.xz"
ENGINE_NAME = "engine-arm64-v8a-r17-dsh0.3.0-abc.tar.xz"


def manifest(abi="arm64-v8a", runtime="r17-dsh0.3.0-abc", base_sha="a" * 64, engine_sha="b" * 64):
    return {
        "schema": 2,
        "abi": abi,
        "runtimeVersion": runtime,
        "dshVersion": "0.3.0",
        "nodeVersion": "24.22.3",
        "ubuntuVersion": "24.04.5",
        "upgrade": {"schema": 1, "baseId": "c" * 64, "ubuntuVersion": "24.04.5", "paths": []},
        "layers": {
            "base": {"asset": "base-%s.tar.xz" % abi, "sha256": base_sha, "bytes": 456},
            "engine": {"asset": "engine-%s.tar.xz" % abi, "sha256": engine_sha, "bytes": 123},
        },
    }


class ContainerAssetsTest(unittest.TestCase):
    def test_build_feed_appends_and_keeps_both_layers(self):
        previous = {"schema": 1, "abi": "arm64-v8a", "offers": [{"sequence": 3, "runtimeVersion": "old"}]}
        feed = build_feed(manifest(), previous, published_at="2026-12-22T00:00:00Z")
        self.assertEqual([o["sequence"] for o in feed["offers"]], [3, 4])
        offer = feed["offers"][-1]
        self.assertEqual(offer["base"]["name"], BASE_NAME)
        self.assertEqual(offer["engine"]["name"], ENGINE_NAME)
        self.assertEqual(offer["base"]["sha256"], "a" * 64)
        self.assertEqual(offer["engine"]["sha256"], "b" * 64)
        self.assertEqual(offer["baseId"], "c" * 64)

    def test_first_offer_is_sequence_one(self):
        self.assertEqual(next_sequence(None), 1)
        self.assertEqual(build_feed(manifest())["offers"][0]["sequence"], 1)

    def test_duplicate_runtime_version_is_refused(self):
        previous = {"schema": 1, "abi": "arm64-v8a", "offers": [{"sequence": 1, "runtimeVersion": "r17-dsh0.3.0-abc"}]}
        with self.assertRaises(ContainerAssetsError):
            build_feed(manifest(), previous)

    def test_wrong_abi_or_schema_is_refused(self):
        with self.assertRaises(ContainerAssetsError):
            build_feed(manifest(abi="x86_64"), {"schema": 1, "abi": "arm64-v8a", "offers": []})
        bad = manifest()
        bad["schema"] = 1
        with self.assertRaises(ContainerAssetsError):
            build_feed(bad)

    def test_unusable_runtime_version_is_refused(self):
        with self.assertRaises(ContainerAssetsError):
            build_feed(manifest(runtime="r17/dsh"))

    def test_main_publishes_both_archives_under_versioned_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            base_data = b"base archive bytes"
            engine_data = b"engine archive bytes"
            m = manifest(
                base_sha=hashlib.sha256(base_data).hexdigest(),
                engine_sha=hashlib.sha256(engine_data).hexdigest(),
            )
            m["layers"]["base"]["bytes"] = len(base_data)
            m["layers"]["engine"]["bytes"] = len(engine_data)
            mpath = os.path.join(tmp, "manifest.json")
            out = os.path.join(tmp, "container", "arm64-v8a", "update.json")
            base_path = os.path.join(tmp, "base-arm64-v8a.tar.xz")
            engine_path = os.path.join(tmp, "engine-arm64-v8a.tar.xz")
            with open(mpath, "w") as f:
                json.dump(m, f)
            with open(base_path, "wb") as f:
                f.write(base_data)
            with open(engine_path, "wb") as f:
                f.write(engine_data)
            main([
                "--manifest", mpath, "--out", out, "--base", base_path, "--engine", engine_path,
            ])
            feed = json.load(open(out))
            offer = feed["offers"][0]
            self.assertEqual(offer["base"]["name"], BASE_NAME)
            self.assertEqual(offer["engine"]["name"], ENGINE_NAME)
            self.assertEqual(open(os.path.join(os.path.dirname(out), BASE_NAME), "rb").read(), base_data)
            self.assertEqual(open(os.path.join(os.path.dirname(out), ENGINE_NAME), "rb").read(), engine_data)
            lines = open(os.path.join(os.path.dirname(out), "SHA256SUMS")).read()
            self.assertIn(BASE_NAME, lines)
            self.assertIn(ENGINE_NAME, lines)
            self.assertIn("update.json", lines)

    def test_wrong_archive_is_refused_before_writing_sums(self):
        with tempfile.TemporaryDirectory() as tmp:
            mpath = os.path.join(tmp, "manifest.json")
            out = os.path.join(tmp, "container", "arm64-v8a", "update.json")
            base_path = os.path.join(tmp, "base-arm64-v8a.tar.xz")
            with open(mpath, "w") as f:
                json.dump(manifest(), f)
            with open(base_path, "wb") as f:
                f.write(b"x")
            with self.assertRaises(ContainerAssetsError):
                main(["--manifest", mpath, "--out", out, "--base", base_path])
            self.assertFalse(os.path.exists(os.path.join(os.path.dirname(out), "SHA256SUMS")))


if __name__ == "__main__":
    unittest.main()
