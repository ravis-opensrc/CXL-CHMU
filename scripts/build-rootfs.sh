#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

if [[ $# != 2 ]]; then
    echo "Usage: bash scripts/build-rootfs.sh ROOT BUILD" >&2
    exit 2
fi
for tool in python3 skopeo umoci flock sha256sum mktemp mv find chmod; do
    command -v "$tool" >/dev/null || {
        echo "build-rootfs: missing dependency: $tool" >&2
        exit 1
    }
done
root=$(cd -- "$1" && pwd -P)
mkdir -p -- "$2"
build=$(cd -- "$2" && pwd -P)
recipe=$root/configs/guest-root.json
script=$root/scripts/build-rootfs.sh
cache=$build/.rootfs-cache
mkdir -p -- "$cache"
exec 9>"$cache/lock"
flock 9

source_image=$(python3 - "$recipe" <<'PY'
import json, re, sys
recipe = json.load(open(sys.argv[1]))
source = recipe['source']
if not re.fullmatch(r'docker://docker.io/library/python@sha256:[0-9a-f]{64}', source):
    raise SystemExit('build-rootfs: expected pinned official Python image')
if (recipe['os'], recipe['architecture']) != ('linux', 'amd64'):
    raise SystemExit('build-rootfs: only linux/amd64 is supported')
print(source)
PY
)
key=$(cat "$recipe" "$script" | sha256sum | cut -d ' ' -f 1)
entry=$cache/$key
stage=
link=
cleanup() {
    [[ -z $stage ]] || rm -rf -- "$stage"
    [[ -z $link ]] || rm -f -- "$link"
}
trap cleanup EXIT

verify_rootfs() {
    python3 - "$1" "$recipe" <<'PY'
import json, os, pathlib, stat, struct, sys
root = pathlib.Path(sys.argv[1])
recipe = json.load(open(sys.argv[2]))

def resolve(name):
    # Resolve absolute guest symlinks relative to the guest, never the host.
    todo = list(pathlib.PurePosixPath(name).parts)
    parts = []
    links = 0
    while todo:
        part = todo.pop(0)
        if part in ('/', '.', ''):
            continue
        if part == '..':
            if not parts:
                raise SystemExit('build-rootfs: guest path escapes root')
            parts.pop()
            continue
        candidate = root.joinpath(*parts, part)
        if candidate.is_symlink():
            links += 1
            if links > 40:
                raise SystemExit('build-rootfs: guest symlink loop')
            target = os.readlink(candidate)
            if target.startswith('/'):
                parts = []
            todo = list(pathlib.PurePosixPath(target).parts) + todo
        else:
            parts.append(part)
    return root.joinpath(*parts)

for name in (recipe['python'], recipe['shell'], '/bin/mount', '/bin/mkdir',
             '/bin/cat', '/bin/sleep'):
    path = resolve(name)
    mode = path.stat().st_mode
    if not stat.S_ISREG(mode) or not mode & 0o111:
        raise SystemExit('build-rootfs: missing executable ' + name)
    with path.open('rb') as stream:
        header = stream.read(20)
    if (header[:6] != b'\x7fELF\x02\x01' or
            len(header) < 20 or struct.unpack('<H', header[18:20])[0] != 62):
        raise SystemExit('build-rootfs: expected x86-64 ELF: ' + name)
for name in ('proc', 'sys', 'dev', 'run'):
    path = root / name
    if path.is_symlink() or not path.is_dir():
        raise SystemExit('build-rootfs: invalid mountpoint /' + name)
print('build-rootfs: verified x86-64 Python, shell, utilities and mountpoints',
      file=sys.stderr)
PY
}

if [[ ! -f $entry/complete ]]; then
    stage=$(mktemp -d "$cache/.stage.XXXXXXXX")
    skopeo inspect --override-os linux --override-arch amd64 \
        "$source_image" >"$stage/source.json"
    python3 - "$stage/source.json" <<'PY'
import json, sys
image = json.load(open(sys.argv[1]))
if (image.get('Os'), image.get('Architecture')) != ('linux', 'amd64'):
    raise SystemExit('build-rootfs: image is not linux/amd64')
PY
    skopeo copy --override-os linux --override-arch amd64 \
        "$source_image" "oci:$stage/image:guest"
    umoci unpack --rootless --image "$stage/image:guest" "$stage/bundle"
    mkdir -p "$stage/bundle/rootfs/"{proc,sys,dev,run}
    # Rootless 9p exports preserve the host uid. Clear setuid/setgid modes
    # so mount, started by guest PID 1, keeps its guest root identity.
    find "$stage/bundle/rootfs" -type f -perm /6000 -exec chmod a-s {} +
    verify_rootfs "$stage/bundle/rootfs"
    mv -- "$stage/bundle/rootfs" "$stage/rootfs"
    rm -rf -- "$stage/bundle" "$stage/image"
    cp -- "$recipe" "$stage/recipe.json"
    printf '%s\n' "$key" >"$stage/complete"
    mv -- "$stage" "$entry"
    stage=
fi
verify_rootfs "$entry/rootfs"
# A new recipe publishes a new immutable generation. Existing readers keep
# their old generation until they finish cloning it.
if [[ -e $build/rootfs-base && ! -L $build/rootfs-base ]]; then
    echo "build-rootfs: refusing to replace non-symlink $build/rootfs-base" >&2
    exit 1
fi
link=$build/.rootfs-link.$$
ln -s ".rootfs-cache/$key/rootfs" "$link"
mv -Tf -- "$link" "$build/rootfs-base"
link=
printf '%s\n' "$build/rootfs-base"
