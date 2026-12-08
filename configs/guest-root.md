<!-- SPDX-License-Identifier: GPL-3.0-only -->

`bash scripts/build-rootfs.sh ROOT BUILD` produces `BUILD/rootfs-base`.
Run on Linux with Bash, Python 3 (standard library only), skopeo, umoci,
util-linux (`flock`) and GNU coreutils installed. No Docker daemon, sudo,
package installation, container execution, or PyYAML is needed.

The JSON recipe pins the Docker Official Image Python 3.13.18 slim-bookworm
Linux amd64 manifest, rather than a mutable tag or multi-platform index.
The upstream source is https://github.com/docker-library/python and the
registry is https://hub.docker.com/_/python. The image includes Python,
Debian shell and core utilities. Image and dependency licenses remain their
own; the build script is GPL-3.0-only.

Skopeo verifies content-addressed layers; umoci applies OCI layers rootlessly
in disposable staging. Metadata must say Linux amd64, and Python, shell and
essential utilities must be executable x86-64 ELF files. `/proc`, `/sys`,
`/dev` and `/run` exist for the boot overlay's mounts. No image entrypoint,
package manager, or networking startup scripts are run. The caller supplies
the guest init and any guest network configuration. The builder clears
setuid and setgid bits on regular files for the rootless 9p export.

The output is an atomically published symlink into `BUILD/.rootfs-cache`.
Cache generations depend on both the JSON recipe and complete build script;
only successfully verified generations are published. A lock serializes
writers and failed staging is removed. A warm cache needs no network.
Cached trees are immutable by contract: clone the symlink's contents into
a separate writable staging directory before adding overlays. Never boot
or modify the cached tree directly. File modes remain those of the image
so a clone has working package and temporary directories. The builder does
not garbage-collect older generations while other callers may be cloning.
