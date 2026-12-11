#!/usr/bin/env python3
"""Install the CalculiX bundle (``build_ccx_bundle.sh``), checked by its sha256.

    python3 install_ccx.py --sha256 <hex> [--bundle <file>] [--url <url> ...]
                           --dest <install dir> [--link <path of a link to bin/ccx>]

The bundle is taken from ``--bundle`` when that file exists, else downloaded from each ``--url``
in turn; whichever it is, it must hash to ``--sha256`` or nothing is installed.  It is unpacked
next to ``--dest`` and moved into place, so a failed install leaves the old one, and ``--link``
(repeatable) gets a symbolic link to ``<dest>/bin/ccx``.  The installed ``ccx -v`` must print
the bundle's version.  Standard library only, so it runs in any Python 3.8 or later.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request


def _sha256(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for block in iter(lambda: fh.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def fetch(bundle: str | None, urls: list[str], sha256: str, into: str) -> str:
    """The path of a verified copy of the bundle under ``into``."""
    tried = []
    if bundle and os.path.isfile(bundle):
        if _sha256(bundle) == sha256:
            return bundle
        tried.append(f"{bundle}: sha256 {_sha256(bundle)}")
    for url in urls:
        target = os.path.join(into, "bundle.tar.xz")
        try:
            with urllib.request.urlopen(url, timeout=120) as response, open(target, "wb") as fh:
                shutil.copyfileobj(response, fh)
        except OSError as exc:
            tried.append(f"{url}: {exc}")
            continue
        got = _sha256(target)
        if got == sha256:
            return target
        tried.append(f"{url}: sha256 {got}")
    raise SystemExit(
        f"install_ccx: no copy of the bundle hashes to {sha256}:\n  " + "\n  ".join(tried or ["nothing to try"])
    )


def install(archive: str, dest: str, links: list[str]) -> str:
    dest = os.path.abspath(dest)
    parent = os.path.dirname(dest)
    os.makedirs(parent, exist_ok=True)
    staging = tempfile.mkdtemp(prefix=".ccx-install-", dir=parent)
    try:
        with tarfile.open(archive, "r:xz") as tar:
            members = tar.getmembers()
            tops = {m.name.split("/", 1)[0] for m in members}
            if len(tops) != 1:
                raise SystemExit(f"install_ccx: the bundle has {len(tops)} top folders, not one")
            for member in members:  # nothing may land outside the staging folder
                if member.name.startswith("/") or ".." in member.name.split("/"):
                    raise SystemExit(f"install_ccx: unsafe path in the bundle: {member.name}")
            try:
                tar.extractall(staging, filter="tar")
            except TypeError:  # a Python without extraction filters
                tar.extractall(staging)
        root = os.path.join(staging, tops.pop())
        ccx = os.path.join(root, "bin", "ccx")
        proc = subprocess.run([ccx, "-v"], capture_output=True, text=True, env={"PATH": "/usr/bin:/bin"})
        if "Version" not in proc.stdout:
            raise SystemExit(f"install_ccx: the bundled ccx does not run here: {proc.stdout}{proc.stderr}")
        retired = dest + ".old"
        if os.path.lexists(retired):
            shutil.rmtree(retired)
        if os.path.lexists(dest):
            os.rename(dest, retired)
        os.rename(root, dest)
        if os.path.lexists(retired):
            shutil.rmtree(retired)
    finally:
        shutil.rmtree(staging, ignore_errors=True)
    for link in links:  # replaced in one rename, so a solve starting meanwhile finds one or the other
        os.makedirs(os.path.dirname(os.path.abspath(link)), exist_ok=True)
        temporary = f"{link}.new-{os.getpid()}"
        os.symlink(os.path.join(dest, "bin", "ccx"), temporary)
        os.replace(temporary, link)
    return os.path.join(dest, "bin", "ccx")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--bundle")
    parser.add_argument("--url", action="append", default=[])
    parser.add_argument("--dest", required=True)
    parser.add_argument("--link", action="append", default=[])
    args = parser.parse_args(argv)
    with tempfile.TemporaryDirectory() as scratch:
        archive = fetch(args.bundle, args.url, args.sha256.lower(), scratch)
        ccx = install(archive, args.dest, args.link)
    with open(os.path.join(args.dest, "BUNDLE_SHA256"), "w") as fh:
        fh.write(args.sha256.lower() + "\n")
    print(ccx)
    return 0


if __name__ == "__main__":
    sys.exit(main())
