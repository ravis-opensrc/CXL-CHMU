#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Verify guest verdict and placement independently of QEMU's exit code."""

import sys
from pathlib import Path


def verify(log, workload, threshold):
    lines = log.splitlines()
    results = [line for line in lines if line.startswith("CHMU_RESULT ")]
    if len(results) != 1 or lines.count("E2E-GUEST-DONE") != 1:
        raise ValueError("missing or duplicate result or completion marker")
    if any(line.startswith("CHMU_FAILURE ") for line in lines):
        raise ValueError("guest reported failure")
    fields = dict(token.split("=", 1) for token in results[0].split()[1:])
    if fields["workload"] != workload:
        raise ValueError("guest reported a different workload")
    counters = {key: int(fields[key]) for key in
                ("parsed", "untranslated", "applied", "sz_applied")}
    if any(value < 0 for value in counters.values()):
        raise ValueError("guest reported a negative counter")
    if workload != "hotmem" or threshold not in (3, 1000):
        if fields["status"] != "observe" or fields["mode"] != "custom":
            raise ValueError("expected an observation-only verdict")
        return results[0]

    applied = counters["sz_applied"]
    parsed = counters["parsed"]
    placement = (int(fields["hot_n0"]), int(fields["hot_n1"]))
    expected = "positive" if threshold == 3 else "negative"
    if fields["status"] != "pass" or fields["mode"] != expected or parsed <= 0:
        raise ValueError("wrong guest verdict or no CHMU records")
    if threshold == 3 and (applied <= 0 or counters["applied"] <= 0 or placement != (512, 0)):
        raise ValueError("hotmem did not promote all 512 hot pages")
    if threshold == 1000 and (applied != 0 or counters["applied"] != 0 or placement != (0, 512)):
        raise ValueError("negative control migrated data")
    return results[0]


if __name__ == "__main__":
    path, workload, threshold = sys.argv[1:]
    try:
        print(verify(Path(path).read_text(errors="replace"), workload, int(threshold)))
    except (OSError, KeyError, ValueError) as exc:
        sys.exit(f"Guest verification failed: {exc}. See {path}")
