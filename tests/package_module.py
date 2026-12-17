#!/usr/bin/env python3
"""Deterministically pack guard.jar (stored DEX) and installable Magisk/KSU/APatch module ZIP."""
import argparse
import hashlib
import os
import re
import sys
import zipfile

FIXED_DT = (2026, 12, 17, 16, 0, 0)
EXEC_FILES = {
    "customize.sh",
    "service.sh",
    "action.sh",
    "control.sh",
    "uninstall.sh",
    "bin/supervisor.sh",
    "bin/logsink.sh",
}
REQUIRED_ROOT = {
    "module.prop",
    "customize.sh",
    "skip_mount",
    "service.sh",
    "action.sh",
    "control.sh",
    "uninstall.sh",
    "bin/supervisor.sh",
    "bin/logsink.sh",
    "config/packages.txt",
    "config/settings.properties",
    "config/logging.conf",
    "guard.jar",
    "guard.jar.sha256",
}


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def read_version(module_prop_path: str) -> str:
    with open(module_prop_path, "r", encoding="utf-8") as f:
        for line in f:
            if line.startswith("version="):
                val = line.split("=", 1)[1].strip()
                if re.fullmatch(r"[A-Za-z0-9._-]+", val):
                    return val
                raise ValueError(f"Unsafe version string in module.prop: {val!r}")
    raise ValueError("version= not found in module.prop")


def make_zipinfo(arcname: str, mode: int, compress_type: int) -> zipfile.ZipInfo:
    zi = zipfile.ZipInfo(arcname)
    zi.date_time = FIXED_DT
    zi.compress_type = compress_type
    zi.create_system = 3  # Unix
    zi.external_attr = (0o100000 | mode) << 16
    return zi


def build_guard_jar(dex_dir: str, out_jar: str, out_sha: str) -> str:
    dex_files = sorted(
        f for f in os.listdir(dex_dir)
        if re.fullmatch(r"classes[0-9]*\.dex", f)
    )
    if not dex_files or "classes.dex" not in dex_files:
        raise FileNotFoundError(f"classes.dex not found in {dex_dir}")

    os.makedirs(os.path.dirname(os.path.abspath(out_jar)), exist_ok=True)
    with zipfile.ZipFile(out_jar, "w", compression=zipfile.ZIP_STORED) as zf:
        for name in dex_files:
            with open(os.path.join(dex_dir, name), "rb") as f:
                data = f.read()
            zf.writestr(make_zipinfo(name, 0o644, zipfile.ZIP_STORED), data)

    with open(out_jar, "rb") as f:
        digest = sha256_bytes(f.read())
    with open(out_sha, "w", encoding="utf-8", newline="\n") as f:
        f.write(digest + "\n")
    return digest


def build_module_zip(current_dir: str, guard_jar: str, guard_sha_file: str, out_zip: str) -> str:
    with open(guard_jar, "rb") as f:
        jar_bytes = f.read()
    with open(guard_sha_file, "r", encoding="utf-8") as f:
        expected_sha = f.read().strip()
    actual_sha = sha256_bytes(jar_bytes)
    if actual_sha != expected_sha:
        raise ValueError(f"guard.jar SHA mismatch: expected {expected_sha}, got {actual_sha}")

    entries = {}
    for root, dirs, files in os.walk(current_dir):
        dirs.sort()
        for fname in sorted(files):
            full = os.path.join(root, fname)
            rel = os.path.relpath(full, current_dir).replace(os.sep, "/")
            if rel in ("guard.jar", "guard.jar.sha256"):
                continue
            with open(full, "rb") as f:
                raw = f.read()
            if rel.endswith((".sh", ".java", ".properties", ".conf", ".txt", ".prop")):
                if b"\r" in raw:
                    raise ValueError(f"CR byte detected in {rel}")
            mode = 0o755 if rel in EXEC_FILES or rel.endswith(".sh") else 0o644
            entries[rel] = (raw, mode)

    entries["guard.jar"] = (jar_bytes, 0o644)
    entries["guard.jar.sha256"] = ((expected_sha + "\n").encode("utf-8"), 0o644)

    missing = REQUIRED_ROOT - set(entries.keys())
    if missing:
        raise ValueError(f"Missing required module files: {sorted(missing)}")

    os.makedirs(os.path.dirname(os.path.abspath(out_zip)), exist_ok=True)
    with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for rel in sorted(entries.keys()):
            raw, mode = entries[rel]
            zf.writestr(make_zipinfo(rel, mode, zipfile.ZIP_DEFLATED), raw)

    # Verify produced archive
    with zipfile.ZipFile(out_zip, "r") as zf:
        bad = zf.testzip()
        if bad is not None:
            raise ValueError(f"Corrupted ZIP entry: {bad}")
        names = set(zf.namelist())
        if any(n.startswith("current/") for n in names):
            raise ValueError("Nested current/ folder found in module ZIP")
        if sha256_bytes(zf.read("guard.jar")) != zf.read("guard.jar.sha256").decode("utf-8").strip():
            raise ValueError("guard.jar SHA mismatch inside module ZIP")
        for sh_name in EXEC_FILES:
            perm = (zf.getinfo(sh_name).external_attr >> 16) & 0o777
            if perm != 0o755:
                raise ValueError(f"Expected 0755 on {sh_name}, got {oct(perm)}")

    with open(out_zip, "rb") as f:
        return sha256_bytes(f.read())


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dex-dir", required=True)
    ap.add_argument("--current-dir", default="current")
    ap.add_argument("--dist-dir", default="dist")
    ap.add_argument("--d8-version", default="unknown")
    ap.add_argument("--commit", default="local")
    args = ap.parse_args()

    version = read_version(os.path.join(args.current_dir, "module.prop"))
    guard_jar = os.path.join(args.dist_dir, "guard.jar")
    guard_sha_file = os.path.join(args.dist_dir, "guard.jar.sha256")
    module_zip = os.path.join(args.dist_dir, f"EventGuard-v{version}.zip")

    jar_sha = build_guard_jar(args.dex_dir, guard_jar, guard_sha_file)
    zip_sha = build_module_zip(args.current_dir, guard_jar, guard_sha_file, module_zip)

    info_path = os.path.join(args.dist_dir, "BUILD_INFO.txt")
    with open(info_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(
            f"version={version}\n"
            f"commit={args.commit}\n"
            f"d8={args.d8_version}\n"
            f"module_zip={os.path.basename(module_zip)}\n"
            f"module_zip_sha256={zip_sha}\n"
            f"guard_jar_sha256={jar_sha}\n"
        )

    print(f"[OK] guard.jar SHA-256: {jar_sha}")
    print(f"[OK] {module_zip} SHA-256: {zip_sha}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
