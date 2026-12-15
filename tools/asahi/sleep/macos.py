# SPDX-License-Identifier: GPL-2.0-only
"""Loaded on the second computer by m1n1 run_guest.py -m."""
import json
import os
import time


def install(hypervisor, output):
    if hypervisor.adt["/chosen"].chip_id != 0x6000:
        raise ValueError("The register ranges are for T6000 (M1 Pro) only")

    # T6000 Linux device tree: PMGR power controllers, fabric and DCS.
    # The mailbox offsets are relative to the SMC ASC in Apple's device tree.
    smc = hypervisor.adt["/arm-io/smc"].get_reg(0)[0]
    if smc != 0x290400000:
        raise ValueError(f"Unexpected SMC base {smc:#x}")

    def record(evt, block):
        row = dict(host_ns=time.monotonic_ns(), block=block, cpu=evt.flags.CPU,
                   op="write" if evt.flags.WRITE else "read", width=1 << evt.flags.WIDTH,
                   multi=bool(evt.flags.MULTI), addr=hex(evt.addr), data=hex(evt.data))
        output.write(json.dumps(row) + "\n")
        output.flush()

    for block, start, size in (
        ("pmgr", 0x28e080000, 0x1c000),
        ("fabric", 0x28e20c000, 0x400),
        ("dcs", 0x28e20c800, 0x400),
        ("smc_tx", smc + 0x8800, 16),
        ("smc_rx", smc + 0x8830, 16),
    ):
        # add_tracer defaults to ASYNC. Never replace a read or a write.
        hypervisor.add_tracer(range(start, start + size), "sleeplyboys",
                              read=record if block == "smc_rx" else None,
                              write=None if block == "smc_rx" else record, block=block)


if __name__ == "<hv_script>":
    path = os.environ["SLEEP_TRACE"]
    with_fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    sleep_trace = os.fdopen(with_fd, "w")
    install(hv, sleep_trace)
    print(f"Recording T6000 PMGR and SMC traffic to {path}")
