#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Validate the emulation profile and launch one QEMU guest."""

import argparse
import json
import os
import re
import shlex
import socket
import sys
from pathlib import Path


def profile(path):
    cfg = json.loads(path.read_text())
    if cfg["machine"] != "q35" or cfg["accelerator"] != "tcg":
        raise ValueError("CHMU requires the q35 machine and TCG")
    if cfg["chmu_port"] != 4443:
        raise ValueError("the pinned cache plugin requires CHMU port 4443")
    if not re.fullmatch(r"[A-Za-z0-9_-]+", cfg["cpu"]):
        raise ValueError("invalid CPU model")
    for key in ["cpus", "memory_slots"]:
        if type(cfg[key]) is not int or cfg[key] < 1:
            raise ValueError(f"invalid {key}")
    for key in ["ram", "max_ram", "cxl_memory", "cxl_window"]:
        if not re.fullmatch(r"[1-9][0-9]*[MG]", cfg[key]):
            raise ValueError(f"{key} must be a size in MiB or GiB")
    for key, value in cfg["cache"].items():
        if not re.fullmatch(r"[a-z0-9_]+", key) or type(value) is not int or value < 1:
            raise ValueError(f"invalid cache parameter {key}")
    if cfg["cache"].get("hotness") != 1:
        raise ValueError("CHMU monitoring requires cache.hotness=1")
    return cfg


def qemu_path(path):
    return str(path).replace(",", ",,")


def command(cfg, prefix, rootfs, duration, threshold, workload, serial_log):
    return [
        str(prefix / "bin/qemu-system-x86_64"),
        "-no-user-config",
        "-M", f'{cfg["machine"]},cxl=on',
        "-accel", cfg["accelerator"],
        "-cpu", cfg["cpu"],
        "-smp", str(cfg["cpus"]),
        "-m", f'{cfg["ram"]},maxmem={cfg["max_ram"]},slots={cfg["memory_slots"]}',
        "-object", f'memory-backend-ram,id=vmem0,share=on,size={cfg["cxl_memory"]}',
        "-device", "pxb-cxl,bus_nr=12,bus=pcie.0,id=cxl.1",
        "-device", "cxl-rp,port=0,bus=cxl.1,id=root_port13,chassis=0,slot=2",
        "-device", "cxl-type3,bus=root_port13,volatile-memdev=vmem0,id=cxl-vmem0,"
                   f'sn=3,chmu-port={cfg["chmu_port"]}',
        "-M", f'cxl-fmw.0.targets.0=cxl.1,cxl-fmw.0.size={cfg["cxl_window"]}',
        "-plugin", qemu_path(prefix / "lib/qemu/libcache.so") + "," +
                   ",".join(f"{key}={value}" for key, value in cfg["cache"].items()),
        "-fsdev", f"local,id=hostroot,path={qemu_path(rootfs)},security_model=none,readonly=on",
        "-device", "virtio-9p-pci,bus=pcie.0,fsdev=hostroot,mount_tag=hostroot",
        "-display", "none", "-serial", f"file:{serial_log}", "-monitor", "none",
        "-nic", "none",
        "-no-reboot", "-kernel", str(prefix / "boot/bzImage"),
        "-append", "console=ttyS0 panic=-1 root=hostroot rootfstype=9p "
                   "rootflags=trans=virtio,version=9p2000.L ro init=/chmu/guest/init.sh "
                   f"e2e_dur={duration} e2e_wmin={threshold} chmu_workload={workload}",
    ]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("profile", type=Path)
    parser.add_argument("--check-port", action="store_true")
    parser.add_argument("--prefix", type=Path)
    parser.add_argument("--rootfs", type=Path)
    parser.add_argument("--serial-log", type=Path)
    parser.add_argument("--duration", type=int, default=60)
    parser.add_argument("--threshold", type=int, default=3)
    parser.add_argument("--workload", choices=("hotmem", "mlc", "multiload", "custom"),
                        default="hotmem")
    args = parser.parse_args()
    try:
        cfg = profile(args.profile)
        if args.check_port:
            with socket.socket() as probe:
                probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                probe.bind(("127.0.0.1", cfg["chmu_port"]))
            return 0
        if args.prefix is None or args.rootfs is None or args.serial_log is None:
            parser.error("--prefix, --rootfs and --serial-log are required for launch")
        argv = command(cfg, args.prefix, args.rootfs, args.duration,
                       args.threshold, args.workload, args.serial_log)
        print("+ " + shlex.join(argv), flush=True)
        os.execv(argv[0], argv)
    except (OSError, KeyError, TypeError, ValueError) as exc:
        print(f"QEMU configuration or launch failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
