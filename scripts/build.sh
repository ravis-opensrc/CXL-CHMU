#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

die() { printf 'build: %s\n' "$*" >&2; exit 1; }
[[ $# == 5 ]] || die 'usage: build.sh ROOT BUILD PREFIX JOBS REBUILD(0|1)'
ROOT=$(cd "$1" && pwd -P)
[[ $4 =~ ^[1-9][0-9]*$ ]] || die 'JOBS must be a positive integer'
[[ $5 == 0 || $5 == 1 ]] || die 'REBUILD must be 0 or 1'
JOBS=$4 REBUILD=$5
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] ||
    die 'requires an x86_64 Linux host (or x86_64 Linux VM)'
for tool in git make sha256sum cmp install flock; do
    command -v "$tool" >/dev/null || die "missing tool: $tool"
done
mkdir -p "$2" "$3"
BUILD=$(cd "$2" && pwd -P)
PREFIX=$(cd "$3" && pwd -P)
[[ $BUILD != / && $PREFIX != / && $BUILD != "$ROOT" && $PREFIX != "$ROOT" ]] ||
    die 'BUILD and PREFIX must be dedicated directories'
[[ $BUILD != "$PREFIX" && $BUILD != "$PREFIX/"* && $PREFIX != "$BUILD/"* ]] ||
    die 'BUILD and PREFIX must not overlap'
for source in linux qemu damo; do
    for dest in "$BUILD" "$PREFIX"; do
        [[ $dest != "$ROOT/$source" && $dest != "$ROOT/$source/"* &&
           "$ROOT/$source" != "$dest/"* ]] || die 'output directory overlaps a source tree'
    done
done
exec 9>"$BUILD/.build.lock"
flock -n 9 || die 'another build is using BUILD'
exec 8>"$PREFIX/.install.lock"
flock -n 8 || die 'another build is using PREFIX'
STATE=$BUILD/.state
mkdir -p "$STATE"
trap 'rm -f "$STATE"/*.tmp' EXIT
fragment=$ROOT/configs/linux.config.fragment
[[ -s $fragment ]] || die "missing configuration fragment: $fragment"

pin() {
    local name=$1 expected actual
    expected=$(git -C "$ROOT" ls-tree HEAD -- "$name" | awk '$1 == "160000" {print $3}')
    [[ -n $expected && ( -f $ROOT/$name/.git || -d $ROOT/$name/.git ) ]] ||
        die "initialize pinned submodule: $name"
    actual=$(git -C "$ROOT/$name" rev-parse HEAD)
    [[ $actual == "$expected" ]] || die "$name HEAD does not match the gitlink"
    [[ -z $(git -C "$ROOT/$name" status --porcelain --untracked-files=normal) ]] ||
        die "$name has source changes or untracked files"
    printf '%s\n' "$actual"
}
linux_pin=$(pin linux)
qemu_pin=$(pin qemu)
CC=${CC:-cc}
CXX=${CXX:-c++}
export CC CXX
for variable in CROSS_COMPILE KCONFIG_CONFIG KBUILD_OUTPUT DESTDIR; do
    [[ -z ${!variable-} ]] || die "unset $variable for this native build"
done
# Compiler wrappers belong in PATH; compiler variables name one executable.
command -v "$CC" >/dev/null || die "missing compiler: $CC"
command -v "$CXX" >/dev/null || die "missing compiler: $CXX"

inputs() {
    printf 'schema=1\ncomponent=%s\ncommit=%s\nprefix=%s\n' "$1" "$2" "$PREFIX"
    printf 'compiler=%s\ncxx=%s\n' "$(command -v "$CC")" "$(command -v "$CXX")"
    "$CC" --version
    "$CXX" --version
    printf 'CFLAGS=%s\nCXXFLAGS=%s\nCPPFLAGS=%s\nLDFLAGS=%s\n' \
        "${CFLAGS-}" "${CXXFLAGS-}" "${CPPFLAGS-}" "${LDFLAGS-}"
    printf 'KCFLAGS=%s\nKCPPFLAGS=%s\nKBUILD_BUILD_TIMESTAMP=%s\n' \
        "${KCFLAGS-}" "${KCPPFLAGS-}" "${KBUILD_BUILD_TIMESTAMP-}"
    sha256sum "$ROOT/scripts/build.sh"
}
inputs linux "$linux_pin" >"$STATE/linux.inputs.tmp"
{
    printf 'options=ARCH=x86_64 defconfig kvm_guest.config merge_config olddefconfig bzImage\n'
    sha256sum "$fragment"
} >>"$STATE/linux.inputs.tmp"
inputs qemu "$qemu_pin" >"$STATE/qemu.inputs.tmp"
printf 'options=x86_64-softmmu plugins virtfs no-docs no-werror no-slirp\n' >>"$STATE/qemu.inputs.tmp"

cached() {
    [[ $REBUILD == 0 && -f $STATE/$1.inputs && -f $STATE/$1.outputs ]] &&
        cmp -s "$STATE/$1.inputs.tmp" "$STATE/$1.inputs" &&
        sha256sum --status -c "$STATE/$1.outputs"
}
reset_build() {
    [[ ! -L $BUILD/$1 ]] || die "refusing symlink build directory: $1"
    rm -f "$STATE/$1.inputs" "$STATE/$1.outputs"
    rm -rf "$BUILD/$1"
    mkdir -p "$BUILD/$1"
}
record() {
    local component=$1
    shift
    sha256sum "$@" >"$STATE/$component.outputs.tmp"
    mv "$STATE/$component.outputs.tmp" "$STATE/$component.outputs"
    mv "$STATE/$component.inputs.tmp" "$STATE/$component.inputs"
}
verify_config() {
    local line
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^CONFIG_[A-Z0-9_]+=[ym]$ ]] || continue
        grep -qxF "$line" "$BUILD/linux/.config" || die "kernel config requirement lost: $line"
    done <"$fragment"
}
linux_make() {
    make -C "$ROOT/linux" O="$BUILD/linux" ARCH=x86_64 \
        CC="$CC" HOSTCC="$CC" HOSTCXX="$CXX" "$@"
}
if cached linux; then
    verify_config
    printf 'linux: verified cached outputs\n'
else
    reset_build linux
    linux_make defconfig
    linux_make kvm_guest.config
    (cd "$ROOT/linux" && bash scripts/kconfig/merge_config.sh -m -O "$BUILD/linux" \
        "$BUILD/linux/.config" "$fragment")
    linux_make olddefconfig
    verify_config
    linux_make -j"$JOBS" bzImage
    [[ -s $BUILD/linux/arch/x86/boot/bzImage ]] || die 'kernel build produced no bzImage'
    install -D -m 644 "$BUILD/linux/arch/x86/boot/bzImage" "$PREFIX/boot/bzImage"
    cmp "$BUILD/linux/arch/x86/boot/bzImage" "$PREFIX/boot/bzImage"
    record linux "$PREFIX/boot/bzImage" "$BUILD/linux/.config"
    printf 'linux: built and installed\n'
fi
if cached qemu; then
    [[ -x $PREFIX/bin/qemu-system-x86_64 ]] || die 'installed QEMU is not executable'
    "$PREFIX/bin/qemu-system-x86_64" --version
    printf 'qemu: verified cached outputs\n'
else
    reset_build qemu
    (cd "$BUILD/qemu" && "$ROOT/qemu/configure" --prefix="$PREFIX" \
        --cc="$CC" --cxx="$CXX" \
        --target-list=x86_64-softmmu --enable-plugins --enable-virtfs --disable-docs \
        --disable-werror --disable-slirp)
    make -C "$BUILD/qemu" -j"$JOBS"
    [[ -s $BUILD/qemu/contrib/plugins/libcache.so ]] || die 'QEMU build produced no cache plugin'
    make -C "$BUILD/qemu" install
    install -D -m 755 "$BUILD/qemu/contrib/plugins/libcache.so" "$PREFIX/lib/qemu/libcache.so"
    [[ -x $PREFIX/bin/qemu-system-x86_64 ]] || die 'QEMU installation produced no executable'
    "$PREFIX/bin/qemu-system-x86_64" --version
    cmp "$BUILD/qemu/contrib/plugins/libcache.so" "$PREFIX/lib/qemu/libcache.so"
    record qemu "$PREFIX/bin/qemu-system-x86_64" "$PREFIX/lib/qemu/libcache.so" \
        "$PREFIX/share/qemu/bios-256k.bin" "$PREFIX/share/qemu/vgabios-stdvga.bin" \
        "$PREFIX/share/qemu/linuxboot_dma.bin"
    printf 'qemu: built and installed\n'
fi
