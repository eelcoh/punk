"""Measure fresh Firecracker boots of the Hermit Mongo shortener."""

import hashlib
import os
import json
import statistics
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path


def metadata(path):
    with path.open("rb") as stream:
        return {"bytes": path.stat().st_size, "sha256": hashlib.file_digest(stream, "sha256").hexdigest()}


def peak_rss(pid):
    for line in Path(f"/proc/{pid}/status").read_text().splitlines():
        if line.startswith("VmHWM:"):
            return int(line.split()[1])
    raise RuntimeError(f"Firecracker PID {pid} has no VmHWM")


def boot(firecracker, config, results, index, guest_ip):
    serial_path = results / f"firecracker-serial-{index}.log"
    http = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with serial_path.open("wb") as serial:
        start = time.monotonic()
        vm = subprocess.Popen(
            [firecracker, "--no-api", "--config-file", str(config)],
            stdout=serial,
            stderr=subprocess.STDOUT,
        )
        try:
            while time.monotonic() - start < 90:
                if vm.poll() is not None:
                    raise RuntimeError(f"Firecracker exited with status {vm.returncode}")
                try:
                    with http.open(f"http://{guest_ip}:8080/stats", timeout=1) as response:
                        if response.status == 200 and response.read():
                            return {
                                "boot_to_response_ms": round((time.monotonic() - start) * 1000, 2),
                                "peak_vmm_rss_kib": peak_rss(vm.pid),
                            }
                except (urllib.error.URLError, TimeoutError, ConnectionError):
                    pass
                time.sleep(0.05)
            raise RuntimeError("The Hermit shortener did not return HTTP 200 on /stats")
        finally:
            if vm.poll() is None:
                vm.terminate()
                try:
                    vm.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    vm.kill()
                    vm.wait()


def main():
    firecracker, loader, guest, results = map(lambda value: Path(value).resolve(), sys.argv[1:])
    machine = {
        "boot-source": {
            "kernel_image_path": str(loader),
            "initrd_path": str(guest),
            # The disposable Mongo on the isolated tap has no credentials.
            "boot_args": (
                "env=MONGO_URL=mongodb://172.31.42.1:27017/?replicaSet=rs0&directConnection=true&tls=false "
                "env=MONGO_DATABASE=firecracker_spike env=PORT=8080"
            ),
        },
        "drives": [],
        "machine-config": {"vcpu_count": 1, "mem_size_mib": 256, "smt": False},
        "network-interfaces": [{
            "iface_id": "eth0", "host_dev_name": "punkfc0"
        }],
    }
    boot_args = machine["boot-source"]["boot_args"]
    runs = []
    report = {
        "backend": "Firecracker KVM with the Hermit Firecracker loader",
        "guest_profile": "virtio-mmio without pci or acpi",
        "vcpu_count": 1,
        "guest_memory_mib": 256,
        "guest_elf": metadata(guest),
        "loader": metadata(loader),
        "runs": runs,
    }
    # Record artifact metadata even when the guest does not complete boot.
    report_file = results / "firecracker-hermit-results.json"
    report_file.write_text(json.dumps(report, indent=2) + "\n")
    for index in range(1, 11):
        try:
            # The runner can reset the KVM device ACL between fresh VMMs.
            # Keep Firecracker itself under the unprivileged runner account.
            if not os.access("/dev/kvm", os.R_OK | os.W_OK):
                subprocess.run(
                    ["sudo", "setfacl", "-m", f"u:{os.getuid()}:rw", "/dev/kvm"],
                    check=True,
                )
            # A fresh DHCP reservation also avoids reusing the host's ARP entry.
            address = index + 1
            guest_ip = f"172.31.42.{address}"
            guest_mac = f"02:00:00:00:42:{address:02x}"
            machine["network-interfaces"][0]["guest_mac"] = guest_mac
            machine["boot-source"]["boot_args"] = (
                f"{boot_args} env=BASE_URL=http://{guest_ip}:8080"
            )
            config = results / f"firecracker-hermit-{index}.json"
            config.write_text(json.dumps(machine, indent=2) + "\n")
            result = boot(firecracker, config, results, index, guest_ip)
        except (RuntimeError, subprocess.CalledProcessError) as error:
            serial = results / f"firecracker-serial-{index}.log"
            if serial.is_file():
                print("\n".join(serial.read_text(errors="replace").splitlines()[-50:]), flush=True)
            runs.append({"error": str(error)})
            report_file.write_text(json.dumps(report, indent=2) + "\n")
            raise
        result.update(guest_ip=guest_ip, guest_mac=guest_mac)
        runs.append(result)
        print(f"Boot {index}: {result}", flush=True)
        report_file.write_text(json.dumps(report, indent=2) + "\n")
    samples = [run["boot_to_response_ms"] for run in runs]
    report["median_boot_to_response_ms"] = statistics.median(samples)
    report["max_boot_to_response_ms"] = max(samples)
    report_file.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
