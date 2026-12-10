#!/bin/sh
# Build an x86_64 NDK shadow that runs its host tools under qemu-x86_64.
#
# The kernel here has no binfmt_misc, so nothing can transparently execute
# x86_64 ELF; every host tool must be invoked through the emulator explicitly.
# The shadow keeps the NDK layout identical, so AGP's toolchain file, CMake and
# ninja resolve the paths they already expect.
set -eu

REAL=${1:?usage: make-ndk-shadow.sh <real-ndk-dir> <shadow-dir>}
SHADOW=${2:?usage: make-ndk-shadow.sh <real-ndk-dir> <shadow-dir>}
QEMU=/usr/bin/qemu-x86_64
HOST=linux-x86_64

rm -rf "$SHADOW"
mkdir -p "$SHADOW"

# Everything except the host tool binaries is used as-is.
for entry in "$REAL"/* "$REAL"/.[!.]*; do
  [ -e "$entry" ] || continue
  name=$(basename "$entry")
  [ "$name" = "toolchains" ] && continue
  ln -s "$entry" "$SHADOW/$name"
done

mkdir -p "$SHADOW/toolchains"
for entry in "$REAL"/toolchains/*; do
  [ -e "$entry" ] || continue
  name=$(basename "$entry")
  [ "$name" = "llvm" ] && continue
  ln -s "$entry" "$SHADOW/toolchains/$name"
done

mkdir -p "$SHADOW/toolchains/llvm/prebuilt"
for entry in "$REAL"/toolchains/llvm/prebuilt/*; do
  [ -e "$entry" ] || continue
  name=$(basename "$entry")
  [ "$name" = "$HOST" ] && continue
  ln -s "$entry" "$SHADOW/toolchains/llvm/prebuilt/$name"
done

REAL_BIN="$REAL/toolchains/llvm/prebuilt/$HOST/bin"
SHADOW_HOST="$SHADOW/toolchains/llvm/prebuilt/$HOST"
mkdir -p "$SHADOW_HOST/bin"

# Non-bin payload (sysroot, lib, share, python3) is architecture-neutral or
# loaded by the emulated process, so link it through untouched.
for entry in "$REAL"/toolchains/llvm/prebuilt/$HOST/*; do
  [ -e "$entry" ] || continue
  name=$(basename "$entry")
  [ "$name" = "bin" ] && continue
  ln -s "$entry" "$SHADOW_HOST/$name"
done

wrapped=0
linked=0
for entry in "$REAL_BIN"/*; do
  [ -e "$entry" ] || continue
  name=$(basename "$entry")
  # Many tools are symlinks (clang -> clang-21); test the resolved target.
  target=$(readlink -f "$entry")
  if file -b -L "$target" | grep -q '^ELF 64-bit LSB.*x86-64'; then
    # -0 keeps the tool's own argv[0]: lld decides ld.lld vs ld64.lld vs lld-link
    # from it, and without it every link fails with "lld is a generic driver".
    cat > "$SHADOW_HOST/bin/$name" <<EOF
#!/bin/sh
exec $QEMU -0 "$SHADOW_HOST/bin/$name" "$target" "\$@"
EOF
    chmod +x "$SHADOW_HOST/bin/$name"
    wrapped=$((wrapped + 1))
  else
    ln -s "$entry" "$SHADOW_HOST/bin/$name"
    linked=$((linked + 1))
  fi
done

# clang re-execs itself for -cc1 and for the linker, and the kernel cannot exec
# x86_64 at all without binfmt_misc. -fintegrated-cc1 keeps the frontend in-process;
# --ld-path points the link step at the ld.lld wrapper instead of a sibling binary.
CLANG_TARGET=$(readlink -f "$REAL_BIN/clang")
for name in clang clang++; do
  cat > "$SHADOW_HOST/bin/$name" <<EOF
#!/bin/sh
for a in "\$@"; do
  case "\$a" in -cc1|-cc1as) exec $QEMU -0 "$SHADOW_HOST/bin/$name" "$CLANG_TARGET" "\$@" ;; esac
done
case " \$* " in
  *" -c "*) exec $QEMU -0 "$SHADOW_HOST/bin/$name" "$CLANG_TARGET" -fintegrated-cc1 "\$@" ;;
esac
exec $QEMU -0 "$SHADOW_HOST/bin/$name" "$CLANG_TARGET" -fintegrated-cc1 --ld-path="$SHADOW_HOST/bin/ld.lld" "\$@"
EOF
  chmod +x "$SHADOW_HOST/bin/$name"
done

echo "wrapped=$wrapped linked=$linked shadow=$SHADOW"
"$SHADOW_HOST/bin/clang" --version | head -1
