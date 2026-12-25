#!/usr/bin/env python3
"""Optional release symbol upload. No source bundles, credentials or app data are uploaded."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import urllib.request

CLI_URL = "https://github.com/getsentry/sentry-cli/releases/download/3.8.0/"
# By sys.platform: the iOS job uploads from a Mac, the Mac app's symbols go up from GitHub's Ubuntu runner (x86_64).
CLI = {
    "darwin": ("sentry-cli-Darwin-universal", "2c26914636c47ab9bf9e710484ad7b44d371cbec8bd29cafb36b3cf877bf4285"),
    "linux": ("sentry-cli-Linux-x86_64", "13f8cb34ae01a6a272d7d7c22e277a105286615b4020de900ea95a8de47cdbb6"),
}


def upload(products, environment):
    required = ("SHEPHERD_SENTRY_DSN", "SENTRY_ORG", "SENTRY_PROJECT", "SENTRY_AUTH_TOKEN")
    if not all(environment.get(key, "").strip() for key in required):
        print("::notice::Sentry symbol upload is not configured; retaining release dSYM archives.")
        return
    symbols = sorted(Path(products).glob("*.dSYM"))
    if not symbols:
        raise RuntimeError("No release dSYMs found")
    with tempfile.TemporaryDirectory(prefix="shepherd-sentry-") as temporary:
        binary = Path(temporary) / "sentry-cli"
        name, checksum = CLI[sys.platform]
        with urllib.request.urlopen(CLI_URL + name, timeout=30) as response:
            data = response.read(64 * 1024 * 1024 + 1)
        if hashlib.sha256(data).hexdigest() != checksum:
            raise RuntimeError("Sentry CLI checksum mismatch")
        binary.write_bytes(data)
        binary.chmod(0o700)
        # Keep credentials in the environment, never argv or output. Do not upload source files.
        subprocess.run(
            [str(binary), "debug-files", "upload", "--wait", *map(str, symbols)],
            env=dict(environment), check=True, timeout=180,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
    print("Sentry release symbols uploaded.")


def failure_reason(error, environment):
    """What went wrong, without any credential: sentry-cli's last lines of output, or the error."""
    if isinstance(error, subprocess.CalledProcessError):
        output = b"\n".join(part for part in (error.stderr, error.stdout) if part).decode(errors="replace")
        lines = [line.strip() for line in output.splitlines() if line.strip()][-8:]
        reason = f"sentry-cli exited {error.returncode}" + (": " + " | ".join(lines) if lines else "")
    else:
        reason = f"{type(error).__name__}: {error}"
    for key in ("SENTRY_AUTH_TOKEN", "SHEPHERD_SENTRY_DSN"):
        value = environment.get(key, "").strip()
        if value:
            reason = reason.replace(value, "***")
    return reason[:1000]


if __name__ == "__main__":
    try:
        upload(sys.argv[1], os.environ)
    except Exception as error:
        print("::warning::Sentry symbol upload failed (" + failure_reason(error, os.environ)
              + "); use the release dSYM archive to retry.")
        sys.exit(1)
