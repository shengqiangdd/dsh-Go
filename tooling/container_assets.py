#!/usr/bin/env python3
"""Generate the manual container update feed (container/<abi>/update.json).

Reads a schema-2 manifest from a RUNTIME_LAYERS=1 build and appends an offer
with both base and engine archives. Unlike the engine feed, an offer may change
baseId: the app replaces Ubuntu/Python as well as the engine and carries /root.

    python3 tooling/container_assets.py \
        --manifest runtime/out/arm64-v8a/assets/runtime/manifest.json \
        --base runtime/out/arm64-v8a/assets/runtime/base-arm64-v8a.tar.xz \
        --engine runtime/out/arm64-v8a/assets/runtime/engine-arm64-v8a.tar.xz \
        --out container/arm64-v8a/update.json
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


class ContainerAssetsError(Exception):
    pass


def _read_json(path):
    with open(path, "r", encoding="utf-8") as source:
        return json.load(source)


def _atomic_write(path, text):
    directory = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".container-assets-", suffix=".tmp")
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


def _layer(manifest, name, abi, runtime_version):
    layers = manifest.get("layers")
    layer = layers.get(name) if isinstance(layers, dict) else None
    if not isinstance(layer, dict):
        raise ContainerAssetsError("manifest has no layers.%s" % name)
    for key in ("asset", "sha256"):
        if not isinstance(layer.get(key), str) or not layer[key]:
            raise ContainerAssetsError("layers.%s.%s is missing" % (name, key))
    if not isinstance(layer.get("bytes"), int) or layer["bytes"] <= 0:
        raise ContainerAssetsError("layers.%s.bytes is missing" % name)
    archive_name = "%s-%s-%s.tar.xz" % (name, abi, runtime_version)
    if not RUNTIME_VERSION.match(archive_name):
        raise ContainerAssetsError("unusable archive name: %r" % (archive_name,))
    return {
        "name": archive_name,
        "size": layer["bytes"],
        "sha256": layer["sha256"],
    }


def offer_from_manifest(manifest, sequence, *, notes="", published_at=None):
    if manifest.get("schema") != 2:
        raise ContainerAssetsError("manifest schema must be 2 (RUNTIME_LAYERS=1)")
    abi = manifest.get("abi")
    if abi not in SUPPORTED_ABI:
        raise ContainerAssetsError("unsupported abi: %r" % (abi,))
    upgrade = manifest.get("upgrade")
    if not isinstance(upgrade, dict) or not upgrade.get("baseId"):
        raise ContainerAssetsError("manifest has no upgrade.baseId")
    runtime_version = manifest.get("runtimeVersion")
    if not isinstance(runtime_version, str) or not RUNTIME_VERSION.match(runtime_version):
        raise ContainerAssetsError("manifest has no usable runtimeVersion")
    offer = {
        "sequence": sequence,
        "runtimeVersion": runtime_version,
        "dshVersion": manifest.get("dshVersion", ""),
        "nodeVersion": manifest.get("nodeVersion", ""),
        "baseId": upgrade["baseId"],
        "ubuntuVersion": manifest.get("ubuntuVersion", ""),
        "notes": notes,
        "base": _layer(manifest, "base", abi, runtime_version),
        "engine": _layer(manifest, "engine", abi, runtime_version),
    }
    if published_at:
        offer["publishedAt"] = published_at
    return offer


def next_sequence(previous):
    if not previous:
        return 1
    offers = previous.get("offers") or []
    sequences = [offer.get("sequence", 0) for offer in offers if isinstance(offer, dict)]
    return max([0, *[s for s in sequences if isinstance(s, int)]]) + 1


def build_feed(manifest, previous=None, *, sequence=None, notes="", published_at=None):
    abi = manifest.get("abi")
    if previous is not None:
        if previous.get("schema") != FEED_SCHEMA:
            raise ContainerAssetsError("previous feed schema must be %d" % FEED_SCHEMA)
        if previous.get("abi") != abi:
            raise ContainerAssetsError("previous feed abi %r != manifest abi %r" % (previous.get("abi"), abi))
    if sequence is None:
        sequence = next_sequence(previous)
    if not isinstance(sequence, int) or sequence <= 0:
        raise ContainerAssetsError("sequence must be a positive integer")
    offer = offer_from_manifest(manifest, sequence, notes=notes, published_at=published_at)
    offers = list((previous or {}).get("offers") or [])
    if any(o.get("runtimeVersion") == offer["runtimeVersion"] for o in offers if isinstance(o, dict)):
        raise ContainerAssetsError("runtimeVersion %s is already in the previous feed" % offer["runtimeVersion"])
    offers.append(offer)
    return {"schema": FEED_SCHEMA, "abi": abi, "offers": offers}


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def write_sha256sums(path, entries):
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
    parser.add_argument("--base", help="built base-<abi>.tar.xz")
    parser.add_argument("--engine", help="built engine-<abi>.tar.xz")
    args = parser.parse_args(argv)

    manifest = _read_json(args.manifest)
    previous_path = args.previous or args.out
    previous = _read_json(previous_path) if os.path.exists(previous_path) else None
    feed = build_feed(
        manifest,
        previous,
        sequence=args.sequence,
        notes=args.notes,
        published_at=args.published_at or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    )
    offer = feed["offers"][-1]
    out_dir = os.path.dirname(os.path.abspath(args.out)) or "."
    _atomic_write(args.out, json.dumps(feed, indent=2, ensure_ascii=False) + "\n")

    sums = args.sha256sums or os.path.join(out_dir, "SHA256SUMS")
    entries = []
    for key, source in (("base", args.base), ("engine", args.engine)):
        want = offer[key]
        if not source:
            continue
        if os.path.getsize(source) != want["size"] or sha256_file(source) != want["sha256"]:
            raise ContainerAssetsError("%s archive does not match the manifest" % key)
        published = os.path.join(out_dir, want["name"])
        if os.path.abspath(source) != os.path.abspath(published):
            tmp = published + ".tmp"
            shutil.copyfile(source, tmp)
            os.replace(tmp, published)
        entries.append((want["name"], published))
    entries.append(("update.json", args.out))
    write_sha256sums(sums, entries)
    print("wrote %s (sequence %d, base %s, engine %s)" % (
        args.out, offer["sequence"], offer["base"]["name"], offer["engine"]["name"]))


if __name__ == "__main__":
    try:
        main()
    except ContainerAssetsError as error:
        print("container_assets: %s" % error, file=sys.stderr)
        sys.exit(1)
