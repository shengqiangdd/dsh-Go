#!/usr/bin/env python3
"""Generate the engine-layer update feed (engine/<abi>/update.json).

Reads the schema-2 manifest written by a RUNTIME_LAYERS=1 build
(runtime/out/<abi>/assets/runtime/manifest.json) and appends one offer to
the previous feed. The sequence keeps counting up; runtimeVersion is a
content hash and is never ordered.

    python3 tooling/engine_assets.py \
        --manifest runtime/out/arm64-v8a/assets/runtime/manifest.json \
        --archive runtime/out/arm64-v8a/assets/runtime/engine-arm64-v8a.tar.xz \
        --out engine/arm64-v8a/update.json

The archive is copied next to update.json under its versioned feed name, so
the directory is ready for services/share-worker/scripts/publish-engine.sh.
The previous feed (if any) is the same file; --previous points elsewhere.
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
from datetime import datetime, timezone

FEED_SCHEMA = 1
SUPPORTED_ABI = ("arm64-v8a", "x86_64")
RUNTIME_VERSION = re.compile(r"^[A-Za-z0-9._-]+$")


class EngineAssetsError(Exception):
    pass


def _read_json(path):
    with open(path, "r", encoding="utf-8") as source:
        return json.load(source)


def _atomic_write(path, text):
    directory = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".engine-assets-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as target:
            target.write(text)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def offer_from_manifest(manifest, sequence, *, notes="", published_at=None):
    """The single offer for this build, or EngineAssetsError."""
    if manifest.get("schema") != 2:
        raise EngineAssetsError("manifest schema must be 2 (RUNTIME_LAYERS=1)")
    abi = manifest.get("abi")
    if abi not in SUPPORTED_ABI:
        raise EngineAssetsError("unsupported abi: %r" % (abi,))
    layers = manifest.get("layers")
    engine = layers.get("engine") if isinstance(layers, dict) else None
    if not isinstance(engine, dict):
        raise EngineAssetsError("manifest has no layers.engine")
    upgrade = manifest.get("upgrade")
    if not isinstance(upgrade, dict) or not upgrade.get("baseId"):
        raise EngineAssetsError("manifest has no upgrade.baseId")
    runtime_version = manifest.get("runtimeVersion")
    if not isinstance(runtime_version, str) or not RUNTIME_VERSION.match(runtime_version):
        raise EngineAssetsError("manifest has no usable runtimeVersion")
    for key in ("asset", "sha256"):
        if not isinstance(engine.get(key), str) or not engine[key]:
            raise EngineAssetsError("layers.engine.%s is missing" % key)
    if not isinstance(engine.get("bytes"), int) or engine["bytes"] <= 0:
        raise EngineAssetsError("layers.engine.bytes is missing")
    # The feed name carries the content version: the same path must never serve
    # different bytes, or the immutable download cache keeps the old archive.
    archive_name = "engine-%s-%s.tar.xz" % (abi, runtime_version)
    if not RUNTIME_VERSION.match(archive_name) or not archive_name.endswith(".tar.xz"):
        raise EngineAssetsError("unusable archive name: %r" % (archive_name,))
    offer = {
        "sequence": sequence,
        "runtimeVersion": runtime_version,
        "dshVersion": manifest.get("dshVersion", ""),
        "nodeVersion": manifest.get("nodeVersion", ""),
        "baseId": upgrade["baseId"],
        "ubuntuVersion": manifest.get("ubuntuVersion", ""),
        "notes": notes,
        "archive": {
            "name": archive_name,
            "size": engine["bytes"],
            "sha256": engine["sha256"],
        },
    }
    if published_at:
        offer["publishedAt"] = published_at
    return offer


def next_sequence(previous):
    """One more than the largest sequence in the previous feed (or 1)."""
    if not previous:
        return 1
    offers = previous.get("offers") or []
    sequences = [offer.get("sequence", 0) for offer in offers if isinstance(offer, dict)]
    return max([0, *[s for s in sequences if isinstance(s, int)]]) + 1


def build_feed(manifest, previous=None, *, sequence=None, notes="", published_at=None):
    """Return the new feed object. [previous] is the previous feed (or None)."""
    abi = manifest.get("abi")
    if previous is not None:
        if previous.get("schema") != FEED_SCHEMA:
            raise EngineAssetsError("previous feed schema must be %d" % FEED_SCHEMA)
        if previous.get("abi") != abi:
            raise EngineAssetsError("previous feed abi %r != manifest abi %r" % (previous.get("abi"), abi))
    if sequence is None:
        sequence = next_sequence(previous)
    if not isinstance(sequence, int) or sequence <= 0:
        raise EngineAssetsError("sequence must be a positive integer")
    offer = offer_from_manifest(manifest, sequence, notes=notes, published_at=published_at)
    offers = list((previous or {}).get("offers") or [])
    if any(o.get("runtimeVersion") == offer["runtimeVersion"] for o in offers if isinstance(o, dict)):
        raise EngineAssetsError("runtimeVersion %s is already in the previous feed" % offer["runtimeVersion"])
    offers.append(offer)
    return {"schema": FEED_SCHEMA, "abi": abi, "offers": offers}


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def write_sha256sums(path, entries):
    """`<sha256>  <name>` lines for the named files that exist."""
    lines = []
    for name, file_path in entries:
        lines.append("%s  %s\n" % (sha256_file(file_path), name))
    _atomic_write(path, "".join(lines))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--manifest", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--previous", help="previous feed (default: --out, if it exists)")
    parser.add_argument("--sequence", type=int)
    parser.add_argument("--notes", default="")
    parser.add_argument("--published-at", default=None)
    parser.add_argument("--sha256sums", help="write SHA256SUMS here (default: next to --out)")
    parser.add_argument("--archive", help="built engine-<abi>.tar.xz; copied next to update.json under its feed name")
    args = parser.parse_args(argv)

    manifest = _read_json(args.manifest)
    previous_path = args.previous or args.out
    previous = _read_json(previous_path) if os.path.exists(previous_path) else None
    feed = build_feed(manifest, previous, sequence=args.sequence, notes=args.notes,
                      published_at=args.published_at or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
    offer = feed["offers"][-1]
    out_dir = os.path.dirname(os.path.abspath(args.out)) or "."
    _atomic_write(args.out, json.dumps(feed, indent=2, ensure_ascii=False) + "\n")

    sums = args.sha256sums or os.path.join(out_dir, "SHA256SUMS")
    entries = []
    if args.archive:
        want = offer["archive"]
        if os.path.getsize(args.archive) != want["size"] or sha256_file(args.archive) != want["sha256"]:
            raise EngineAssetsError("archive does not match the manifest's engine layer")
        published = os.path.join(out_dir, want["name"])
        if os.path.abspath(args.archive) != os.path.abspath(published):
            tmp = published + ".tmp"
            shutil.copyfile(args.archive, tmp)
            os.replace(tmp, published)
        entries.append((want["name"], published))
    entries.append(("update.json", args.out))
    write_sha256sums(sums, entries)
    print("wrote %s (sequence %d, archive %s)" % (args.out, offer["sequence"], offer["archive"]["name"]))


if __name__ == "__main__":
    try:
        main()
    except EngineAssetsError as error:
        print("engine_assets: %s" % error, file=sys.stderr)
        sys.exit(1)
