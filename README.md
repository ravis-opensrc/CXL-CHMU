# CXL CHMU promotion test

Run an x86-64 Linux guest with an emulated CXL Hotness Monitoring Unit
(CHMU). QEMU's TCG cache plugin supplies access counts. The guest perf
AUX consumer delivers the records to DAMON, whose policy promotes hot
pages from CXL memory to DRAM.

## Host requirements

Use x86-64 Linux on Intel or AMD, or an x86-64 Linux VM. TCG needs neither
physical CXL hardware nor nested KVM. Allow at least 4 GiB of available
RAM and 12 GiB of free disk for a first build. Leave TCP loopback port
4443 free. Use a Linux filesystem that preserves Unix modes and links.

Install Git, a native C/C++ toolchain, GNU Make, Python 3.9+ with venv,
flex, bison, bc, pkg-config, Perl, Ninja, curl, skopeo, umoci, tar,
gzip, GNU coreutils, util-linux and development headers for libelf,
OpenSSL, GLib 2.66 or newer, pixman, libattr and zlib. Debian and Ubuntu
package names include:

```text
git build-essential python3 python3-venv flex bison bc pkg-config perl
ninja-build curl skopeo umoci tar gzip coreutils util-linux
libelf-dev libssl-dev libglib2.0-dev libpixman-1-dev libattr1-dev zlib1g-dev
```

The launcher reports missing dependencies. The first build needs network
access for source trees, QEMU build dependencies and the guest base.

## Run

After the superproject is published:

```sh
git clone https://github.com/ravis-opensrc/CXL-CHMU.git
cd CXL-CHMU
./run.sh --check
./run.sh
```

The first run initializes the pinned submodules shallowly, builds Linux
and QEMU out of tree, generates the guest root and launches the test.
The next run reuses verified current artifacts. Use `--full-submodules`
on a fresh checkout if you need full source history. The gitlinks pin
the commits. Advance them as an explicit repository change.

```sh
./run.sh --no-launch
./run.sh --prefix "$PWD/install-alt" --jobs 4
./run.sh --duration 40 --threshold 1000
./run.sh --list-workloads
```

Use `--rebuild` to force compilation. Keep checkout and prefix paths
free of whitespace for upstream build tools.

### Expected results

- **Default positive:** CHMU records arrive, DAMON applies nonzero
  bytes, and all 512 hot pages move from CXL to DRAM.
- **Negative control at threshold 1000:** CHMU records arrive, DAMON
  applies zero bytes, and all 512 hot pages remain on CXL.
- **Other thresholds and external workloads:** Report observed counters
  and completion. The built-in placement assertions apply only to the
  two controls above.

The terminal streams the serial console. Each timestamped directory
under `logs/` holds the build log and, for a launch, `serial.log` and
`qemu.log`. A clean emulator exit
without the expected guest result and completion markers fails the run.
TCG timing and record counts vary by host.

## Workloads

`hotmem` is the built-in default. It is compiled as a static x86-64
binary and cached independently of the kernel and QEMU.

The optional adapters accept a user-supplied
[Intel MLC](https://www.intel.com/content/www/us/en/download/736633/intel-memory-latency-checker-intel-mlc.html),
[Multichase multiload](https://github.com/google/multichase), or other
guest workload. Supply an executable command script or a directory
containing a `run.sh` entry point and its inputs:

```sh
./run.sh --workload mlc --workload-dir "$PWD/my-mlc-bundle"
./run.sh --workload multiload --workload-dir "$PWD/my-multiload-bundle"
./run.sh --workload custom --workload-file "$PWD/my-workload.sh"
```

The entry point runs inside the guest after CXL memory is online. Place
the working set on `CHMU_CXL_NODE` (node 1), create the readiness file
named by `CHMU_READY_FILE` after setup, and keep running through the
measurement window. Put scratch files under `/run`. Use
`/chmu/workload/bundle` to locate staged dependencies. See the
[workload protocol](workloads/README.md) for the other environment values.

The adapter does not choose benchmark flags or collect physical
latency/bandwidth measurements. Supply dependencies needed by the
benchmark. Actual MLC and multiload runs are unverified.

## Files and troubleshooting

- `configs/linux.config.fragment` merges into x86-64 defconfig and
  kvm_guest.config. Required options are checked after olddefconfig.
- `configs/qemu.json` and `configs/damo.json` select the emulation
  topology and monitoring policy. The guest supplies the detected PMU
  and CXL range.
- `configs/guest-root.json` pins a small x86-64 image. The launcher
  generates and caches the guest base under `build/` and exports a
  staged copy read-only over 9p. See [rootfs details](configs/guest-root.md).
- `install/` holds the kernel, QEMU and firmware, explicitly staged
  cache plugin, guest scripts, damo and any built workload. A new prefix
  or checkout path causes the launcher to rebuild or restage as needed.

If setup fails, start with `./run.sh --check`. Commit or move dirty
submodule edits and check `git submodule status` for pin drift. Close
other listeners on port 4443. For guest timeouts, find the last milestone
in `serial.log` and inspect emulator diagnostics in `qemu.log`.

## Upstream and license

- [Kunwu Chan's perf AUX kernel-consumer API v2](https://lore.kernel.org/linux-perf-users/20261009160010.1829642-1-kunwu.chan@gmail.com/)
- [Jonathan Cameron's CXL CHMU RFC](https://lore.kernel.org/linux-cxl/20241121101845.1815660-1-Jonathan.Cameron@huawei.com/)
- [Kunwu Chan's DAMON AUX backend proposal](https://lore.kernel.org/damon/20260816142222.689624-1-kunwu.chan@linux.dev/)

The superproject is [GPL-3.0-only](LICENSE). The submodules, guest base
and optional external workloads retain their own licenses.
