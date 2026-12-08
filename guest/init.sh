#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# PID 1 entry for the offline CXL CHMU demonstration guest.
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mount -t tmpfs tmpfs /run
mount -t debugfs debugfs /sys/kernel/debug
mount -t tracefs tracefs /sys/kernel/tracing
export HOME=/run PYTHONDONTWRITEBYTECODE=1
cd /run || exit 1
python3 -u /chmu/guest/run.py
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "CHMU_FAILURE guest_exit=$rc"
fi
sync
poweroff -f
# Do not let PID 1 return if poweroff failed.
while :; do sleep 60; done
