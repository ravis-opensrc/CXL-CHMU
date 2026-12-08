#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
if [[ ${1:-} == --list ]]; then
    printf '%s\n' hotmem mlc multiload custom
    exit 0
fi
[[ $# == 5 ]] || { echo 'usage: build.sh ROOT BUILD PREFIX hotmem REBUILD' >&2; exit 2; }
root=$1 build=$2 prefix=$3 name=$4 rebuild=$5
[[ $name == hotmem ]] || { echo 'external workloads must be staged with --workload-file' >&2; exit 2; }
[[ $rebuild == 0 || $rebuild == 1 ]] || exit 2
compiler=${CHMU_CC:-${CC:-cc}}
mkdir -p "$build/workloads/hotmem" "$prefix/libexec/cxl-chmu/hotmem"
output=$build/workloads/hotmem/hotmem
# Compiler options are explicit shell words; no eval or command substitution.
read -r -a compiler_words <<< "$compiler"
read -r -a extra_flags <<< "${CHMU_CFLAGS:-}"
stamp=$build/workloads/hotmem/build.stamp
fingerprint=$( { cat "$root/workloads/hotmem.c" "$root/workloads/build.sh"; printf '%s\n' "$compiler" "${CHMU_CFLAGS:-}" "$prefix"; "${compiler_words[@]}" --version; } | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
if [[ $rebuild == 1 || ! -x $output || ! -f $stamp || $(cat "$stamp") != "$fingerprint" ]]; then
    "${compiler_words[@]}" ${extra_flags[@]+"${extra_flags[@]}"} -O2 -static -nostdlib -fno-builtin \
        -fno-stack-protector -fno-pie -no-pie "$root/workloads/hotmem.c" -o "$output.tmp"
    mv "$output.tmp" "$output"
    printf '%s\n' "$fingerprint" > "$stamp"
fi
cp "$output" "$prefix/libexec/cxl-chmu/hotmem/hotmem"
cp "$root/workloads/hotmem.sh" "$prefix/libexec/cxl-chmu/hotmem/run.sh"
chmod +x "$prefix/libexec/cxl-chmu/hotmem/hotmem" "$prefix/libexec/cxl-chmu/hotmem/run.sh"
