<!-- SPDX-License-Identifier: GPL-3.0-only -->

`hotmem.c` is preserved byte for byte from the demonstration handoff's
`hotmem.c`. It uses Linux x86-64 system calls without libc. The new wrappers,
builder and guest controller use GPL-3.0-only, as does this superproject.

`bash workloads/build.sh ROOT BUILD PREFIX hotmem REBUILD` builds only
hotmem. `REBUILD` is `0` or `1`; the default compiler is `CC` or `cc`, with
`CHMU_CC` taking precedence and optional extra `CHMU_CFLAGS`. A static
x86-64 Linux compiler is required. The result is
`PREFIX/libexec/cxl-chmu/hotmem/{hotmem,run.sh}`. Source, compiler version,
compiler options, build recipe and prefix determine its separate build
stamp. The wrapper is always refreshed without recompiling the binary.

The launcher stages a selected workload at `/chmu/workload` and executes
`run.sh` using `/bin/sh`. The hotmem wrapper runs the fixed 512 MiB
demonstration, with a 2 MiB hot set, using the preserved source. It checks
all 512 hot pages initially reside on CXL. At the default threshold 3,
the final check requires parsed records, applied bytes and all 512 hot
pages on DRAM. Threshold 1000 requires parsed records, no applied pages
or bytes and all 512 hot pages remaining on CXL. Cold placement is sampled
and is diagnostic; untranslated records are also diagnostic.

`mlc`, `multiload` and `custom` use a user-supplied, self-contained x86-64
Linux entry point at `/chmu/workload/input`. The launcher must make that
file executable. A shell entry point needs a shebang and may use the
guest's `/bin/sh`; do not assume Bash or additional runtime libraries.
The adapters pass no invented workload flags. They do not download or
bundle third-party software. Any license requirements belong to its
supplier. The guest performs no network operations.

Workload environment:

| Variable | Meaning |
| --- | --- |
| `CHMU_CXL_NODE` (`CHMU_NODE`) | Source NUMA node, `1` |
| `CHMU_DRAM_NODE` | DRAM destination, `0` |
| `CHMU_REGION_START`, `CHMU_REGION_END` | Physical range, decimal, end exclusive |
| `CHMU_DURATION` | Requested monitoring duration in guest seconds |
| `CHMU_READY_FILE` | Create `/run/chmu-workload.ready` after setup and traffic start |
| `CHMU_DAX` | Empty: the region is onlined as system RAM, not device DAX |

External entry points own their memory placement and flags. They must
signal readiness within 300 guest seconds and either remain running for
the monitoring interval or finish with status zero after readiness.
Nonzero exits fail the run. Shutdown sends TERM to the workload's process
group, then KILL after ten seconds if necessary, and reaps the entry point.
Workload output is captured and printed at the end. The host timeout
remains the fallback if the guest's kernel or clock stops responding.

The guest loads `/chmu/damo.json` with the Python standard library, fills
the detected PMU type, physical range and command-line threshold, and
prints the resolved policy and command. This JSON is the harness's
declarative CLI profile, not a native damo saved-state schema. Runtime
policy changes do not rebuild hotmem.

The single `CHMU_RESULT` line contains `status=pass` for the two documented
hotmem controls or `status=observe` for external workloads and other
thresholds. It always carries actual parsed, untranslated, applied and
applied-byte counters. Only hotmem supplies measured placement counts.
Observation still requires readiness, successful workload status and
successful damo shutdown; it asserts no workload-specific
promotion result. `E2E-GUEST-DONE` follows only after these checks and
termination. Failures print `CHMU_FAILURE`, omit the completion marker
and power off. Monitoring time is measured after damo starts and excludes
boot, region setup and readiness.
