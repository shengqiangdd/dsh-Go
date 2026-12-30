#!/usr/bin/env python3
"""Replace Flutter assets in an existing debug APK and re-sign it.

For Dart/asset-only iteration this avoids Gradle, Kotlin and the native
toolchain: build a fresh `flutter build bundle` and splice its assets into the
last full APK. The manifest, versionCode, native libraries and Kotlin code stay
those of the base APK, so a full build is still required after Kotlin/native
changes.
"""

import argparse
import os
import shutil
import subprocess
import tempfile
import zipfile


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base-apk", required=True)
    parser.add_argument("--assets-dir", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--apksigner", required=True)
    parser.add_argument("--zipalign", required=True)
    parser.add_argument("--keystore", default=os.path.expanduser("~/.android/debug.keystore"))
    parser.add_argument("--ks-pass", default="android")
    parser.add_argument("--key-pass", default="android")
    parser.add_argument("--key-alias", default="androiddebugkey")
    args = parser.parse_args()

    if not os.path.isfile(args.base_apk):
        raise SystemExit(f"base APK not found: {args.base_apk}")
    if not os.path.isdir(args.assets_dir):
        raise SystemExit(f"Flutter assets dir not found: {args.assets_dir}")
    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    tmp_dir = tempfile.mkdtemp(prefix="dsh-repack-")
    unsigned = os.path.join(tmp_dir, "unsigned.apk")
    aligned = os.path.join(tmp_dir, "aligned.apk")
    try:
        with zipfile.ZipFile(args.base_apk, "r") as src, zipfile.ZipFile(unsigned, "w") as dst:
            for info in src.infolist():
                name = info.filename
                if name.startswith("assets/flutter_assets/"):
                    continue
                if name.startswith("META-INF/") and (
                    name.endswith((".SF", ".RSA", ".DSA", ".EC", ".MF")) or name == "META-INF/MANIFEST.MF"
                ):
                    continue
                if info.is_dir():
                    continue
                dst.writestr(info, src.read(info))
            root = args.assets_dir
            for dirpath, _, files in os.walk(root):
                for filename in files:
                    path = os.path.join(dirpath, filename)
                    rel = os.path.relpath(path, root).replace(os.sep, "/")
                    dst.write(path, f"assets/flutter_assets/{rel}", compress_type=zipfile.ZIP_DEFLATED)

        subprocess.run(
            [args.zipalign, "-f", "-p", "4", unsigned, aligned],
            check=True,
        )
        subprocess.run(
            [
                args.apksigner,
                "sign",
                "--ks",
                args.keystore,
                "--ks-pass",
                f"pass:{args.ks_pass}",
                "--key-pass",
                f"pass:{args.key_pass}",
                "--ks-key-alias",
                args.key_alias,
                "--v1-signing-enabled",
                "false",
                "--v2-signing-enabled",
                "true",
                "--v3-signing-enabled",
                "false",
                "--out",
                args.out,
                aligned,
            ],
            check=True,
        )
        subprocess.run([args.apksigner, "verify", args.out], check=True)
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


if __name__ == "__main__":
    main()
