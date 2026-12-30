#!/usr/bin/env python3
"""Try to move the pinned DSH version to an upstream release.

This is the gate for automated engine follow-up. It installs the target
release with the same pi-ai pin as the current runtime, records the complete
Android and OHOS patch chains on fresh prefixes, and only then updates the
checked-in version, pins and npm lock. Any hunk conflict exits before the
repository is touched, so a broken engine can never be published by the
automation.

    python3 tooling/engine_follow.py                 # latest npm stable
    python3 tooling/engine_follow.py --version 0.3.0-rc.4
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.join(ROOT, "runtime", "build-runtime.sh")
PATCHES = os.path.join(ROOT, "runtime", "patches")
LOCKS = os.path.join(ROOT, "runtime", "locks")
RTBUILD = os.path.join(ROOT, "runtime", "lib", "rtbuild.py")


def run(cmd, cwd=None, check=True):
    return subprocess.run(cmd, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=check)


def current_version():
    text = open(BUILD, encoding="utf-8").read()
    match = re.search(r'^DSH_VERSION="\$\{DSH_VERSION:-([^}]+)\}"', text, re.M)
    if not match:
        sys.exit("engine_follow: cannot read DSH_VERSION from runtime/build-runtime.sh")
    return match.group(1)


def latest_version():
    out = run(["npm", "view", "@deepseek-ai/dsh", "version"]).stdout.strip().splitlines()[-1].strip()
    if not re.fullmatch(r"[0-9A-Za-z.+-]+", out):
        sys.exit("engine_follow: npm returned an unusable version: %r" % out)
    return out


def pi_ai_pin(version):
    lock = os.path.join(LOCKS, "dsh-" + version, "package-lock.json")
    try:
        packages = json.load(open(lock, encoding="utf-8")).get("packages", {})
        found = packages.get("node_modules/@earendil-works/pi-ai", {}).get("version")
    except (OSError, ValueError):
        found = None
    return found if isinstance(found, str) and re.fullmatch(r"[0-9A-Za-z.+-]+", found) else None


def install(version, pi_ai, prefix):
    os.makedirs(prefix, exist_ok=True)
    with open(os.path.join(prefix, "package.json"), "w", encoding="utf-8") as f:
        json.dump({"private": True}, f)
    cmd = ["npm", "install", "--ignore-scripts", "--no-audit", "--no-fund", "--save-exact", "@deepseek-ai/dsh@" + version]
    if pi_ai:
        cmd.append("@earendil-works/pi-ai@" + pi_ai)
    result = run(cmd, cwd=prefix, check=False)
    if result.returncode != 0:
        sys.stderr.write(result.stdout[-4000:])
        sys.exit("engine_follow: npm install @deepseek-ai/dsh@%s failed" % version)


def record(prefix, version, patches, target):
    result = run(
        [sys.executable, "-I", RTBUILD, "patch-dsh", "--prefix", prefix, "--dsh-version", version,
         "--target", target, "--patches", patches, "--record"],
        check=False,
    )
    if result.returncode != 0:
        sys.stderr.write(result.stdout[-4000:])
        return False
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--version", help="target @deepseek-ai/dsh version (default: npm latest)")
    parser.add_argument("--check", action="store_true", help="only compare versions; do not rebase")
    args = parser.parse_args()

    old = current_version()
    target = args.version or latest_version()
    if target == old:
        print("engine_follow: already pinned to %s" % old)
        return 0
    print("engine_follow: %s -> %s" % (old, target))
    if args.check:
        return 0

    pin = pi_ai_pin(old)
    work = tempfile.mkdtemp(prefix="dsh-engine-follow-")
    try:
        prefix = os.path.join(work, "prefix")
        install(target, pin, prefix)
        ohos_prefix = os.path.join(work, "prefix-ohos")
        shutil.copytree(prefix, ohos_prefix, copy_function=os.link, symlinks=True)
        patches = os.path.join(work, "patches")
        shutil.copytree(PATCHES, patches)
        if not record(prefix, target, patches, "android") or not record(ohos_prefix, target, patches, "ohos"):
            sys.stderr.write("engine_follow: patch chain has conflicts; engine stays at %s\n" % old)
            return 2
        # The recorded pins are only copied after both targets applied cleanly.
        shutil.copyfile(os.path.join(patches, "pins.json"), os.path.join(PATCHES, "pins.json"))
        lockdir = os.path.join(LOCKS, "dsh-" + target)
        os.makedirs(lockdir, exist_ok=True)
        for name in ("package.json", "package-lock.json"):
            shutil.copyfile(os.path.join(prefix, name), os.path.join(lockdir, name))
        text = open(BUILD, encoding="utf-8").read()
        text = text.replace('DSH_VERSION="${DSH_VERSION:-%s}"' % old, 'DSH_VERSION="${DSH_VERSION:-%s}"' % target, 1)
        with open(BUILD, "w", encoding="utf-8") as f:
            f.write(text)
        print("engine_follow: recorded %s; build and tests are still required before publishing" % target)
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
