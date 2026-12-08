#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
build=$root/build
prefix=$root/install
duration=60
threshold=3
workload=hotmem
input=
bundle=
jobs=
check=0
launch=1
rebuild=0
full=0

usage() {
    cat <<'EOF'
Usage: ./run.sh [options]
  --check                Check the host and existing checkout
  --no-launch            Build and stage artifacts only
  --rebuild              Rebuild kernel, QEMU and the selected built-in workload
  --prefix DIR           Install artifacts in DIR (default: ./install)
  --jobs N               Limit parallel build jobs
  --full-submodules      Initialize missing submodules without shallow clones
  --duration SECONDS     Guest monitoring interval (default: 60)
  --threshold N          DAMON probe hit threshold (default: 3)
  --workload NAME        hotmem (default), mlc, multiload, or custom
  --workload-file FILE   Self-contained executable or command script for guest
  --workload-dir DIR     Workload bundle containing run.sh and any dependencies
  --list-workloads       Show workload choices
  --help                 Show this help
EOF
}

die() { printf 'CXL-CHMU: %s\n' "$*" >&2; exit 1; }
require_arg() { [[ $# -gt 1 && -n $2 && $2 != --* ]] || die "$1 requires a value"; }
while (( $# )); do
    case $1 in
        --help|-h) usage; exit 0 ;;
        --list-workloads)
            printf '%s\n' 'hotmem     built-in promotion and threshold control' \
                'mlc        user-supplied Intel MLC guest wrapper' \
                'multiload  user-supplied Multichase multiload guest wrapper' \
                'custom     user-supplied guest workload'
            exit 0 ;;
        --check) check=1 ;;
        --no-launch) launch=0 ;;
        --rebuild) rebuild=1 ;;
        --full-submodules) full=1 ;;
        --prefix|--duration|--threshold|--workload|--workload-file|--workload-dir|--jobs)
            require_arg "$@"
            case $1 in
                --prefix) prefix=$2 ;;
                --duration) duration=$2 ;;
                --threshold) threshold=$2 ;;
                --workload) workload=$2 ;;
                --workload-file) input=$2 ;;
                --workload-dir) bundle=$2 ;;
                --jobs) jobs=$2 ;;
            esac
            shift ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
    shift
done

[[ $duration =~ ^[1-9][0-9]{0,3}$ ]] || die "duration must be 1–9999 seconds"
[[ $threshold =~ ^[1-9][0-9]{0,8}$ ]] || die "threshold must be a positive integer"
[[ -z $jobs || $jobs =~ ^[1-9][0-9]{0,3}$ ]] || die "jobs must be a positive integer"
[[ -z $input || -z $bundle ]] || die "select just one workload input option"
case $workload in
    hotmem) [[ -z $input && -z $bundle ]] || die "hotmem uses its built-in workload" ;;
    mlc|multiload|custom)
        if [[ -n $bundle ]]; then
            [[ -f $bundle/run.sh && -r $bundle/run.sh && ! -L $bundle/run.sh ]] ||
                die "$workload bundle requires a readable, non-symlink run.sh"
        else
            [[ -n $input && -f $input && -r $input ]] ||
                die "$workload requires --workload-file or --workload-dir"
        fi ;;
    *) die "unknown workload: $workload (see --list-workloads)" ;;
esac

if [[ $(uname -s) != Linux || $(uname -m) != x86_64 ]]; then
    die "the launcher requires x86-64 Linux; use an x86-64 Linux VM on another host"
fi
missing=()
for tool in git cc c++ make python3 flex bison bc pkg-config perl ninja curl \
            sha256sum timeout flock tar gzip skopeo umoci tail find; do
    command -v "$tool" >/dev/null || missing+=("$tool")
done
if command -v pkg-config >/dev/null; then
    for pkg in libelf openssl 'glib-2.0 >= 2.66' pixman-1 zlib; do
        pkg-config --exists "$pkg" || missing+=("$pkg development files")
    done
fi
if command -v cc >/dev/null; then
    if ! printf '#include <sys/xattr.h>\nint main(void) {return setxattr("", "", 0, 0, 0);}\n' |
        cc -x c - -o /dev/null >/dev/null 2>&1 &&
       ! printf '#include <attr/xattr.h>\nint main(void) {return setxattr("", "", 0, 0, 0);}\n' |
        cc -x c - -o /dev/null -lattr >/dev/null 2>&1; then
        missing+=("xattr development files for QEMU virtio-9p")
    fi
fi
if (( ${#missing[@]} )); then
    printf 'Missing prerequisites:\n' >&2
    printf '  - %s\n' "${missing[@]}" >&2
    exit 1
fi
python3 -m venv --help >/dev/null || die "Python venv support is required by QEMU"
python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' ||
    die "Python 3.9 or newer is required by QEMU"
prefix=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$prefix")
[[ $prefix != / && $prefix != "$root" && $root != "$prefix/"* ]] ||
    die "use a dedicated install prefix"
if [[ $root =~ [[:space:]] || $prefix =~ [[:space:]] ]]; then
    die "Linux and QEMU build paths must not contain whitespace"
fi
case "$prefix/" in
    "$root/linux/"*|"$root/qemu/"*|"$root/damo/"*|"$build/"*)
        die "prefix must be outside the source submodules and build directory" ;;
esac
if (( launch )); then
    python3 "$root/scripts/qemu.py" "$root/configs/qemu.json" --check-port
    available=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
    [[ $available =~ ^[0-9]+$ && $available -ge 4194304 ]] ||
        die "at least 4 GiB of available host memory is required for the default guest"
fi

modules=(linux qemu damo)
check_module() {
    local name=$1 pin actual
    pin=$(git -C "$root" rev-parse "HEAD:$name")
    if [[ ! -e $root/$name/.git ]]; then
        if [[ -d $root/$name && -n $(ls -A -- "$root/$name") ]]; then
            die "$name is uninitialized but its directory is not empty"
        fi
        return
    fi
    actual=$(git -C "$root/$name" rev-parse HEAD)
    [[ $actual == "$pin" ]] || die "$name is at $actual, expected $pin"
    [[ -z $(git -C "$root/$name" status --porcelain --untracked-files=all) ]] ||
        die "$name has local changes; commit or move them before building"
}
for module in "${modules[@]}"; do check_module "$module"; done
free=$(df -Pk "$root" | awk 'END {print $4}')
[[ $free =~ ^[0-9]+$ && $free -ge 1048576 ]] ||
    die "less than 1 GiB free at the checkout; a fresh build needs more"
if [[ ! -s $prefix/boot/bzImage || ! -x $prefix/bin/qemu-system-x86_64 ]]; then
    (( free >= 12582912 )) || die "a fresh build needs at least 12 GiB free"
fi
if (( check )); then
    printf 'Prerequisites and checkout checks passed. Missing submodules initialize on build.\n'
    exit 0
fi

mkdir -p -- "$build" "$prefix" "$root/logs"
exec 9>"$build/run.lock"
flock -n 9 || die "another build or run owns $build"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
logs=$(mktemp -d "$root/logs/$stamp.XXXXXXXX")
for module in "${modules[@]}"; do
    check_module "$module"
    if [[ ! -e $root/$module/.git ]]; then
        if (( full )); then
            git -C "$root" submodule update --init --no-recommend-shallow -- "$module"
        else
            git -C "$root" submodule update --init --depth 1 -- "$module"
        fi
    fi
    check_module "$module"
done

jobs=${jobs:-$(getconf _NPROCESSORS_ONLN)}
printf 'Build log: %s/build.log\n' "$logs"
bash "$root/scripts/build.sh" "$root" "$build" "$prefix" "$jobs" "$rebuild" \
    2>&1 | tee "$logs/build.log"
bash "$root/scripts/build-rootfs.sh" "$root" "$build" \
    2>&1 | tee -a "$logs/build.log"

share=$prefix/share/cxl-chmu
damo_pin=$(git -C "$root/damo" rev-parse HEAD)
damo_stage=$share/damo-$damo_pin
mkdir -p -- "$share/guest"
cp -a -- "$root/guest/." "$share/guest/"
cp -- "$root/configs/damo.json" "$share/damo.json"
if [[ ! -f $damo_stage/.cxl-chmu-complete ]]; then
    [[ ! -e $damo_stage ]] || die "incomplete damo install at $damo_stage; move it aside"
    tmp=$(mktemp -d "$share/.damo.XXXXXXXX")
    trap 'rm -rf -- "$tmp"' EXIT
    git -C "$root/damo" archive "$damo_pin" | tar -x -C "$tmp"
    touch "$tmp/.cxl-chmu-complete"
    mv -- "$tmp" "$damo_stage"
    trap - EXIT
fi
if [[ $workload == hotmem ]]; then
    bash "$root/workloads/build.sh" "$root" "$build" "$prefix" hotmem "$rebuild" \
        2>&1 | tee -a "$logs/build.log"
fi
(( launch )) || { printf 'Build and install complete: %s\n' "$prefix"; exit 0; }

python3 "$root/scripts/qemu.py" "$root/configs/qemu.json" --check-port
stage=$(mktemp -d "$build/guest.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
cp -a -- "$build/rootfs-base/." "$stage/"
mkdir -p -- "$stage/chmu/workload"
cp -a -- "$share/guest" "$stage/chmu/guest"
cp -- "$share/damo.json" "$stage/chmu/damo.json"
cp -a -- "$damo_stage" "$stage/chmu/damo"
if [[ $workload == hotmem ]]; then
    cp -a -- "$prefix/libexec/cxl-chmu/hotmem/." "$stage/chmu/workload/"
else
    install -m 0755 -- "$root/workloads/$workload.sh" "$stage/chmu/workload/run.sh"
    if [[ -n $bundle ]]; then
        mkdir -- "$stage/chmu/workload/bundle"
        cp -a -- "$bundle/." "$stage/chmu/workload/bundle/"
        [[ -f $stage/chmu/workload/bundle/run.sh &&
            ! -L $stage/chmu/workload/bundle/run.sh ]] ||
            die "staged bundle run.sh is not a regular file"
        chmod +x -- "$stage/chmu/workload/bundle/run.sh"
        ln -s bundle/run.sh "$stage/chmu/workload/input"
    else
        install -m 0755 -- "$input" "$stage/chmu/workload/input"
    fi
fi
printf 'Guest log: %s/serial.log\n' "$logs"
touch "$logs/serial.log"
timeout --kill-after=15 "$((duration + 1800))" python3 "$root/scripts/qemu.py" \
        "$root/configs/qemu.json" --prefix "$prefix" --rootfs "$stage" \
        --duration "$duration" --threshold "$threshold" --workload "$workload" \
        --serial-log "$logs/serial.log" </dev/null >"$logs/qemu.log" 2>&1 &
runner=$!
trap 'kill "$runner" 2>/dev/null || true; wait "$runner" || true; rm -rf -- "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
tail -n +1 -s 0.2 --pid="$runner" -f "$logs/serial.log"
if ! wait "$runner"; then
    tail -n 15 "$logs/qemu.log" >&2
    die "QEMU failed or timed out; see $logs/serial.log"
fi
python3 "$root/scripts/result.py" "$logs/serial.log" "$workload" "$threshold"
