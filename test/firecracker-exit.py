#!/usr/bin/env python3
"""Tell a Hermit guest's exit status from a Firecracker failure (#234, ADR 0020).

Firecracker v1.18 exits 1 both when the guest shuts down cleanly and when the
VMM fails, so its own exit status says nothing about the guest. Hermit's
kernel prints `exit status N` on the serial console as the last thing before
it shuts the vCPU down, on every exit path: a normal exit, `exit(N)`, a Rust
panic (abort, N = -1) and a kernel panic (N = 1). Firecracker then logs that
the vCPU stopped with exit reason `Shutdown`.

The guest's status counts only when all of these hold (fail closed):
  - Firecracker's log, which is a separate file and not the serial console,
    says the vCPU stopped with exit reason Shutdown;
  - the serial console has exactly one line that is `exit status N`;
  - that line is the console's last non-empty line.
Anything else is a failure: `guest-failed` when the guest wrote to the
console or its vCPU shut down, `vmm-failed` when neither happened.

  firecracker-exit.py run FIRECRACKER LOADER GUEST OUT_DIR NAME [BOOT_ARGS]
      boots GUEST once, writes OUT_DIR/NAME.{serial,firecracker.log,stderr,json}
      and prints the JSON verdict.
  firecracker-exit.py selftest
      checks the classifier against recorded console and log text.
"""

import json
import re
import subprocess
import sys
from pathlib import Path

REPORT = re.compile(r"exit status (-?[0-9]{1,10})")
SHUTDOWN = "Unexpected exit reason on vcpu run: Shutdown"


def classify(serial: str, firecracker_log: str) -> dict:
    """The verdict for one boot: kind `exit` (with the guest's status) or a failure."""
    lines = [line.rstrip("\r") for line in serial.split("\n")]
    nonempty = [line for line in lines if line.strip()]
    reports = [line for line in nonempty if REPORT.fullmatch(line)]
    shutdown = SHUTDOWN in firecracker_log
    if shutdown and len(reports) == 1 and nonempty[-1] == reports[0]:
        guest = int(REPORT.fullmatch(reports[0]).group(1))
        # As a process exit status: exit(-1) from an abort reads as 255.
        return {"kind": "exit", "guest_status": guest, "status": guest % 256}
    if nonempty or shutdown:
        reason = (
            "the guest stopped without writing anything" if not nonempty else
            "no vCPU shutdown in the Firecracker log" if not shutdown
            else "no exit report" if not reports
            else "more than one exit report" if len(reports) > 1
            else "output after the exit report"
        )
        return {"kind": "guest-failed", "reason": reason, "status": 1}
    return {"kind": "vmm-failed", "reason": "the guest wrote nothing", "status": 1}


def run(firecracker, loader, guest, out_dir, name, boot_args=""):
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    config = out / f"{name}.json.config"
    config.write_text(json.dumps({
        "boot-source": {
            "kernel_image_path": str(loader),
            "initrd_path": str(guest),
            "boot_args": boot_args,
        },
        "machine-config": {"vcpu_count": 1, "mem_size_mib": 256},
        "drives": [],
    }))
    log = out / f"{name}.firecracker.log"
    log.write_text("")  # Firecracker opens an existing file or FIFO.
    serial = out / f"{name}.serial"
    stderr = out / f"{name}.stderr"
    with serial.open("wb") as stdout_file, stderr.open("wb") as stderr_file:
        try:
            proc = subprocess.run(
                [firecracker, "--no-api", "--config-file", str(config),
                 "--log-path", str(log), "--level", "Info"],
                stdin=subprocess.DEVNULL, stdout=stdout_file, stderr=stderr_file,
                timeout=30,
            )
            vmm_status = proc.returncode
        except subprocess.TimeoutExpired:
            vmm_status = None
    verdict = classify(serial.read_text(errors="replace"), log.read_text(errors="replace"))
    if vmm_status is None:
        verdict = {"kind": "guest-failed", "reason": "timed out", "status": 1}
    verdict["name"] = name
    verdict["firecracker_status"] = vmm_status
    (out / f"{name}.json").write_text(json.dumps(verdict, indent=2) + "\n")
    print(json.dumps(verdict))
    return verdict


# Recorded from Firecracker v1.18.0 with Hermit loader v0.5.8 (minimal guest,
# https://github.com/eelcoh/punk/actions/runs/49024101068) and QEMU consoles
# of test/hermit-boot-probe.
FC_GUEST_EXIT = """\
2026-12-12T20:47:08.018658154 [anonymous-instance:fc_vcpu 0] Unexpected exit reason on vcpu run: Shutdown
2026-12-12T20:47:08.018690872 [anonymous-instance:main] Vmm is stopping.
2026-12-12T20:47:08.039120513 [anonymous-instance:main] Firecracker exiting with error. exit_code=1
"""
FC_BAD_KERNEL = """\
2026-12-16T21:54:32.841293147 [anonymous-instance:main] Running Firecracker v1.18.0
2026-12-16T21:54:32.841503904 [anonymous-instance:main] RunWithoutApiError error: Failed to build MicroVM from Json: Configuration for VMM from one single json failed: Boot source error: The kernel file cannot be opened: No such file or directory (os error 2)
2026-12-16T21:54:32.841540081 [anonymous-instance:main] Firecracker exiting with error. exit_code=1
"""
TAIL = "Number of interrupts\r\n[0][FPU]: 1\r\n"


def selftest():
    cases = [
        ("exit 0", "punk-hermit-ready\r\n" + TAIL + "exit status 0\r\n", FC_GUEST_EXIT,
         {"kind": "exit", "status": 0}),
        ("exit 3", "punk-hermit-ready\nboot-probe: mode=exit-3\n" + TAIL + "exit status 3\n",
         FC_GUEST_EXIT, {"kind": "exit", "status": 3}),
        ("rust panic", "thread 'main' (1) panicked at main.rs:17:13:\n" + TAIL + "exit status -1\n",
         FC_GUEST_EXIT, {"kind": "exit", "status": 255}),
        ("kernel panic", "[0][PANIC] panicked at src/mm/mod.rs\n" + TAIL + "exit status 1\n",
         FC_GUEST_EXIT, {"kind": "exit", "status": 1}),
        ("bad kernel path", "", FC_BAD_KERNEL, {"kind": "vmm-failed", "status": 1}),
        ("the guest shut down before writing anything", "", FC_GUEST_EXIT,
         {"kind": "guest-failed", "status": 1}),
        ("guest died without a report", "punk-hermit-ready\n", FC_GUEST_EXIT,
         {"kind": "guest-failed", "status": 1}),
        ("report without a vCPU shutdown", "exit status 0\n", FC_BAD_KERNEL,
         {"kind": "guest-failed", "status": 1}),
        ("Firecracker text on the console does not count",
         "exit status 0\n" + SHUTDOWN + "\n", "", {"kind": "guest-failed", "status": 1}),
        ("a forged report before the real one", "exit status 0\n" + TAIL + "exit status 1\n",
         FC_GUEST_EXIT, {"kind": "guest-failed", "status": 1}),
        ("output after the report", TAIL + "exit status 0\nlate line\n", FC_GUEST_EXIT,
         {"kind": "guest-failed", "status": 1}),
        ("a report inside a log line", "2026 INFO exit status 0\n", FC_GUEST_EXIT,
         {"kind": "guest-failed", "status": 1}),
    ]
    failed = 0
    for name, serial, log, want in cases:
        got = classify(serial, log)
        ok = all(got.get(k) == v for k, v in want.items())
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} [{name}] {got}")
    if failed:
        raise SystemExit(f"{failed} case(s) failed")


if __name__ == "__main__":
    if sys.argv[1:2] == ["selftest"]:
        selftest()
    elif sys.argv[1:2] == ["run"] and len(sys.argv) in (7, 8):
        run(*sys.argv[2:])
    else:
        raise SystemExit(__doc__)
