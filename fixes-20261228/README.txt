dsh-go sdcard wipe — root cause, fixes, and verification (2026-12-28)
======================================================================

ROOT CAUSE
----------
The wipe happened while the main package rootfs was running the full Gradle
unit-test suite (2026-12-27 22:35–22:52).  L2sMigrationTest.kt created a
temporary tree containing directory symlinks:

    root/phone    -> /sdcard
    root/dir-link -> /root

and its @After cleanup called Kotlin File.deleteRecursively() on the temporary
tree.  Kotlin's deleteRecursively() follows directory symlinks, so the cleanup
deleted the contents of the real /sdcard and the main rootfs /root (the
directory entries themselves remained).  The test process ran in the main
package rootfs, which had /sdcard and /root bound, so both real directories
were affected.  This was the direct cause of the wipe.

The main package was configured for root-chroot, but the nsenter invocation
was missing "--" before the command.  Toybox nsenter parsed the "-c" from
"sh -c ..." as its own option and failed with:

    nsenter: Unknown option 'c'

The app then fell back to root-proot.  That fallback did not cause the wipe,
but it meant root-chroot was not working and the root-proot engine had no
static shell guard.

FIXES
-----
1. app/android/app/src/test/kotlin/.../runtime/L2sMigrationTest.kt
   - All cleanup calls now use a symlink-safe deleteTree() helper.
   - deleteTree() deletes symlinks themselves (never follows them), and
     recursively deletes real directories.
   - New regression test cleanupDoesNotFollowDirectorySymlinks() creates a
     symlink to an outside temp directory and verifies the outside file
     survives deleteTree().

2. app/android/app/src/main/kotlin/.../runtime/ChrootLaunch.kt
   - preflight probe: "$NSENTER -t $supervisorPid -m -- $UNSHARE -m $SH -c ..."
   - plan: [NSENTER, "-t", pid, "-m", "--", UNSHARE, "-m", SH, "-c", script]
   - "--" terminates nsenter option parsing so sh -c receives its own "-c".

3. app/android/app/src/test/kotlin/.../runtime/ChrootLaunchTest.kt
   - Updated plan assertions for the new "--" element.

4. runtime/direct/proot-dns.mjs
   - The root-proot preload now also installs the static shell guard used by
     Direct mode.  It wraps child_process spawn/spawnSync/execFile/
     execFileSync/exec/execSync, calls argvSafetyError() and (when options.shell
     is used) assertShellSafe(), then syncBuiltinESMExports().
   - Guard installation is idempotent and is wrapped so an initialization
     failure cannot stop a Node process from starting.
   - New test: runtime/tests/direct/proot-shell-guard.test.mjs

VERIFICATION
------------
- New main APK built from the fixed source:
    /data/local/tmp/dsh-go-2.3.3-main-arm64-debug.apk
    size 310M, sha256 58f7f58891b1b2ff7cc779f682e1ee5c55561d3a5ab432527ddfe3eccb68e2a1
    package io.github.ccch1mneyyy.dsh_app (actual package id has no spaces)
    versionCode 12280042, versionName 2.3.3, debuggable, arm64-v8a
    signed with Eta debug key, cert SHA-256
    290785703d0554f43cf986b527764ff1b55e98343908ca3e7cf4273263f41066
    Also at /sdcard/Download/DSH-Go/dsh-go-2.3.3-main-arm64-debug.apk.

- Installed with pm install -r -d; pm dump confirms:
    versionCode=12280042, versionName=2.3.3, signatures=[461319a3]

- Main package restarted.  Its dsh.log now shows:
    launch method: root-chroot
    DSH is listening at http://127.0.0.1:3080
  At verification the root-chroot engine was PID 8265; the app restarted
  again during the full writeback, and the current root-chroot engine is
  PID 1127 (2026-12-28 01:28).  Port 3080 returns HTTP 401 (auth required),
  which is expected.  The "nsenter: Unknown option 'c'" lines in the log are
  from earlier launches before the rebuild.

- Root-proot guard manual test (using a nonexistent protected path):
    execSync('rm -rf /system/__dsh_guard_test__') -> ERR_DANGEROUS_COMMAND
    spawnSync('bash', ['-c', 'rm -rf /sdcard'])   -> ERR_DANGEROUS_COMMAND
    execSync('true')                              -> succeeds
  The installed main and test runtime rootfs both have the patched
  proot-dns.mjs (3059 bytes).  The currently running test engine (port 3081)
  started before the patch and keeps the old preload in memory; the next test
  engine restart will load the guard.  The main engine is root-chroot, so the
  proot preload is dormant unless a root-proot fallback happens.

- The targeted x64 JUnit tests were not executed: the x64 Flutter build took
  over six minutes and was stopped to free memory for the main APK rebuild.
  The main Kotlin code was compiled by the APK build; the guard was manually
  tested.  The unit-test Kotlin sources do compile successfully:
    :app:compileX64DebugUnitTestKotlin -x :app:compileFlutterBuildX64Debug
    BUILD SUCCESSFUL in 4m 8s (269 tasks)
  To execute the tests in the build environment:
    ./gradlew --no-daemon :app:testX64DebugUnitTest \
      --tests '*ChrootLaunchTest' --tests '*L2sMigrationTest'

FILES IN THIS DIRECTORY
-----------------------
- ChrootLaunch.kt.patch
- L2sMigrationTest.kt.patch
- ChrootLaunchTest.kt.patch
- proot-dns.mjs.patch
- proot-shell-guard.test.mjs
- debug.keystore is NOT in this /sdcard copy.  It is in
  /data/local/tmp/dsh-go-fixes-20261228/debug.keystore and
  /data/adb/backup/dsh-go-signing-20261228/debug.keystore (Eta debug signing
  key; cert SHA-256 29078570...; alias androiddebugkey, store/key password
  "android").
- README.txt (this file)

NOTES
-----
- The old main package signing key (cert be230b6e...) was lost with the main
  rootfs /root wipe.  The main package was updated successfully with the Eta
  debug key, but future updates should use the same Eta key (or the device's
  signature-bypass behavior) to keep the installed data.
- The APK's runtime assets were not rebuilt; the runtime/direct/proot-dns.mjs
  source fix is in the Eta build tree and will be included in the next runtime
  build.  The installed runtime rootfs was hotfixed.
- The restored source tree at /sdcard/Download/dsh-Go has the fixes overlaid:
  ChrootLaunch.kt, L2sMigrationTest.kt, ChrootLaunchTest.kt,
  runtime/direct/proot-dns.mjs, and the new
  runtime/tests/direct/proot-shell-guard.test.mjs.  The sdcard is
  case-insensitive, so /sdcard/Download/DSH-Go and
  /sdcard/Download/dsh-Go are the same directory; the APK, patches, README,
  and deep manifest share its root with the restored source tree.
- Full recovery writeback was completed on 2026-12-28: the full restored/
  tree (including dsh-Go-backups, Recovered_20261225, eta-sessions, eta-v2,
  etc.) is on /sdcard; the old root-dsh/.dsh is backed up at
  /sdcard/Recovered_20261228/root-dsh/.dsh (not merged into the live main
  app).  The source tree remains in /data/local/tmp/recovered-20261228.  See
  RECOVERY-20261228.txt, including the "ETA PREVIOUS INCIDENT" section.
- Eta's previous (2026-12-16) sdcard wipe: Eta's app data/rootfs is intact;
  Eta has no L2sMigrationTest; its production cleanup still has
  symlink-following deleteRecursively paths (SessionWorkspaceStore,
  TerminalPrivateStorage, PluginPackageInstaller).
- The recovered source tree's .git object database is incomplete; the
  complete source snapshot is
  /data/adb/backup/dsh-Go-source-20261227-211222.tar.gz.
