#!/usr/bin/env python3
"""Pick simulators from what this Mac has installed, not from a fixed iOS version.

    scripts/simulator_device.py pick <iphone|ipad|duo>     prints "<device type> <runtime>"
    scripts/simulator_device.py ensure <iphone|ipad|duo>   prints the udid of a reusable "Shepherd Verify" device

A new simulator's first boot is its most expensive one, so verify.py reuses one device per platform.
Exits 69 when no installed runtime has the platform.
"""
from __future__ import annotations

import fcntl
import json
import subprocess
import sys

from machine_queue import VERIFY_DEVICE, lock_path

TYPE = "com.apple.CoreSimulator.SimDeviceType."
# The device the fixtures are drawn for, then any of its family.
PREFERRED = {
    "iphone": ("iPhone-18-Pro", "iPhone-"),
    "ipad": ("iPad-Pro-13-inch-M5-16GB", "iPad-Pro-13-inch", "iPad-"),
    "duo": ("iPhone-Duo",),
}


def simctl(*arguments: str) -> str:
    result = subprocess.run(["xcrun", "simctl", *arguments], capture_output=True, text=True)
    if result.returncode:
        raise SystemExit(f"simctl {arguments[0]}: {result.stderr.strip()}")
    return result.stdout


def pick(platform: str, runtimes: list[dict]) -> tuple[str, str] | None:
    """The preferred device type on the newest available runtime that supports it."""
    newest = sorted((r for r in runtimes if r.get("isAvailable")),
                    key=lambda r: [int(n) for n in r["version"].split(".")], reverse=True)
    for index, wanted in enumerate(PREFERRED[platform]):
        exact = index == 0
        for runtime in newest:
            for device in runtime.get("supportedDeviceTypes", []):
                name = device["identifier"].removeprefix(TYPE)
                if name == wanted or (not exact and name.startswith(wanted) and name != "iPhone-Duo"):
                    return device["identifier"], runtime["identifier"]
    return None


def ensure(platform: str, device_type: str, runtime: str) -> str:
    name = VERIFY_DEVICE + platform
    with lock_path("simulator").with_suffix(".devices").open("a") as file:
        fcntl.flock(file, fcntl.LOCK_EX)
        for owner, devices in json.loads(simctl("list", "devices", "-j"))["devices"].items():
            for device in devices:
                if device["name"] != name:
                    continue
                if owner == runtime and device.get("isAvailable") and device.get("deviceTypeIdentifier") == device_type:
                    return device["udid"]
                if device["state"] == "Shutdown":  # made for a runtime this Mac no longer uses
                    simctl("delete", device["udid"])
        return simctl("create", name, device_type, runtime).strip()


def main(argv: list[str]) -> int:
    if len(argv) != 2 or argv[0] not in ("pick", "ensure") or argv[1] not in PREFERRED:
        print(__doc__)
        return 64
    found = pick(argv[1], json.loads(simctl("list", "runtimes", "-j"))["runtimes"])
    if not found:
        print(f"no installed simulator runtime has {argv[1]}", file=sys.stderr)
        return 69
    print(" ".join(found) if argv[0] == "pick" else ensure(argv[1], *found))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
