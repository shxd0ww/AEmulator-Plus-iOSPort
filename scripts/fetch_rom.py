#!/usr/bin/env python3
"""Resolve one manifest ROM without ever printing its URL or credentials."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_MANIFEST = ROOT / "ci/roms.manifest.json"


class FetchError(RuntimeError):
    pass


def fail(message: str) -> None:
    raise FetchError(message)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def source_compression(entry: dict, source: dict) -> str | None:
    value = source.get("compression")
    if value:
        return str(value).lower().lstrip(".")
    url = source.get("url", "")
    lower = url.lower()
    for suffix in (".zst", ".zstd", ".xz", ".gz", ".lz4", ".7z"):
        if lower.endswith(suffix):
            return suffix.lstrip(".")
    return None


def decompress(artifact: Path, output: Path, compression: str | None) -> None:
    if not compression:
        shutil.copyfile(artifact, output)
        return
    if compression in ("zst", "zstd"):
        if not shutil.which("zstd"):
            fail("zstd is required to decompress the ROM; install zstd")
        subprocess.run(["zstd", "-d", "-q", "-f", str(artifact), "-o", str(output)], check=True)
    elif compression in ("gz", "gzip"):
        with artifact.open("rb") as src, output.open("wb") as dst:
            import gzip
            with gzip.GzipFile(fileobj=src) as gz:
                shutil.copyfileobj(gz, dst)
    elif compression == "xz":
        if not shutil.which("xz"):
            fail("xz is required to decompress the ROM; install xz-utils")
        subprocess.run(["xz", "-d", "-c", str(artifact)], check=True, stdout=output.open("wb"))
    elif compression == "lz4":
        if not shutil.which("lz4"):
            fail("lz4 is required to decompress the ROM; install lz4")
        subprocess.run(["lz4", "-d", "-c", str(artifact)], check=True, stdout=output.open("wb"))
    elif compression == "7z":
        if not shutil.which("7z"):
            fail("7z is required to extract the ROM; install p7zip-full")
        with tempfile.TemporaryDirectory() as extracted:
            subprocess.run(["7z", "x", "-y", f"-o{extracted}", str(artifact)],
                           check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            subprocess.run(["tar", "-C", extracted, "-cf", str(output), "."], check=True)
    else:
        fail(f"compression .{compression} is not supported by fetch-rom.sh")


def download_public(url: str, destination: Path) -> None:
    if not url:
        fail("manifest public source has no URL")
    url = urllib.parse.quote(url, safe=":/?&=#%+")
    request = urllib.request.Request(url, headers={"User-Agent": "AEmulator-ROM-CI/1"})
    with urllib.request.urlopen(request, timeout=120) as response, destination.open("wb") as output:
        shutil.copyfileobj(response, output, length=1024 * 1024)


def download_store(source: dict, destination: Path) -> None:
    key = source.get("key")
    if not key:
        fail("manifest store source has no key")
    endpoint = os.environ.get("ROM_STORE_ENDPOINT")
    bucket = os.environ.get("ROM_STORE_BUCKET")
    key_id = os.environ.get("ROM_STORE_KEY_ID")
    secret = os.environ.get("ROM_STORE_SECRET")
    missing = [name for name, value in (
        ("ROM_STORE_ENDPOINT", endpoint), ("ROM_STORE_BUCKET", bucket),
        ("ROM_STORE_KEY_ID", key_id), ("ROM_STORE_SECRET", secret),
    ) if not value]
    if missing:
        fail("store source requires missing secret(s): " + ", ".join(missing))
    if not shutil.which("aws"):
        fail("aws CLI is required for store sources; install awscli")
    env = dict(os.environ)
    env["AWS_ACCESS_KEY_ID"] = key_id
    env["AWS_SECRET_ACCESS_KEY"] = secret
    env.setdefault("AWS_DEFAULT_REGION", "auto")
    subprocess.run(
        ["aws", "s3", "cp", f"s3://{bucket}/{key}", str(destination),
         "--endpoint-url", endpoint, "--only-show-errors"],
        check=True, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
    )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--id", required=True)
    parser.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST)
    parser.add_argument("--dest", type=Path, default=None,
                        help="copy the decompressed ROM here; default prints the cache path")
    parser.add_argument("--cache-dir", type=Path,
                        default=Path(os.environ.get("AEMU_ROM_CACHE", Path.home() / ".cache/aemu-roms")))
    parser.add_argument("--local-root", type=Path,
                        default=Path(os.environ.get("AEMU_ROM_LOCAL_ROOT", "/opt/aemu-roms")))
    parser.add_argument("--delete-after", action="store_true",
                        help="delete the decompressed copy after copying to --dest")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()

    manifest = json.loads(args.manifest.read_text())
    entry = next((item for item in manifest["roms"] if item["id"] == args.id), None)
    if entry is None:
        fail(f"ROM id {args.id!r} is not in {args.manifest}")

    expected = (entry.get("sha256") or "").strip().lower()
    if len(expected) != 64 or any(c not in "0123456789abcdef" for c in expected):
        fail(
            f"ROM {args.id} has no resolved sha256 in the manifest; "
            "run scripts/update-rom-manifest.py with the verified artifact first"
        )
    expected_size = entry.get("size")
    source = entry.get("source") or {}
    source_type = source.get("type")
    compression = source_compression(entry, source)
    suffix = f".{compression}" if compression else ""

    args.cache_dir.mkdir(parents=True, exist_ok=True)
    artifact = args.cache_dir / f"{expected}{suffix}"
    output = args.cache_dir / f"{expected}.rom"

    if not artifact.exists():
        temporary = artifact.with_suffix(artifact.suffix + ".part")
        temporary.unlink(missing_ok=True)
        try:
            if source_type == "public":
                download_public(source.get("url", ""), temporary)
            elif source_type == "store":
                download_store(source, temporary)
            elif source_type == "local":
                path = Path(source.get("path") or args.local_root / args.id)
                if not path.exists():
                    fail(f"local source for {args.id} does not exist at {path}")
                shutil.copyfile(path, temporary)
            else:
                fail(f"ROM {args.id} has unsupported source type {source_type!r}")
            actual = sha256_file(temporary)
            if actual != expected:
                fail(f"checksum mismatch for {args.id}: expected {expected}, got {actual}")
            size = temporary.stat().st_size
            if expected_size and size != int(expected_size):
                fail(f"size mismatch for {args.id}: expected {expected_size}, got {size}")
            temporary.replace(artifact)
        finally:
            temporary.unlink(missing_ok=True)
    else:
        actual = sha256_file(artifact)
        if actual != expected:
            artifact.unlink(missing_ok=True)
            fail(f"cached checksum mismatch for {args.id}; deleted the bad cache entry")

    if not output.exists():
        temporary = output.with_suffix(".rom.part")
        temporary.unlink(missing_ok=True)
        try:
            decompress(artifact, temporary, compression)
            temporary.replace(output)
        finally:
            temporary.unlink(missing_ok=True)

    if args.dest:
        args.dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(output, args.dest)
        result = args.dest
    else:
        result = output
    payload = {
        "id": args.id,
        "path": str(result),
        "sha256": expected,
        "size": artifact.stat().st_size,
        "compression": compression,
        "source_type": source_type,
    }
    if args.delete_after and args.dest:
        output.unlink(missing_ok=True)
    if args.json:
        print(json.dumps(payload))
    else:
        print(result)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except FetchError as error:
        print(f"fetch-rom: {error}", file=sys.stderr)
        raise SystemExit(1)
